/**
 * Sends Case, code-match, and log context to a Salesforce-hosted LLM through
 * the native Models API (aiplatform namespace, createChatGenerations - same
 * pattern as LLMService.createChatGenerations) and parses back a structured
 * developer diagnosis - root cause hypothesis, suggested fix, confidence,
 * evidence references, and automation eligibility. Goes through the Einstein
 * Trust Layer with no Named Credential, external API key, or callout
 * endpoint. Uses sfdc_ai__DefaultGPT41 (GPT-4.1), a Standard Configuration
 * model included in the existing license - no extra cost or setup.
 */
public with sharing class DeveloperSupportAiDiagnosis {
    private static final String MODEL_API_NAME = 'sfdc_ai__DefaultGPT41';

    private static List<ProblemAnalyzerLog__c> pendingFailureLogs = new List<ProblemAnalyzerLog__c>();

    public class Request {
        @InvocableVariable(required=true description='The Case Id being diagnosed.')
        public Id caseId;
        @InvocableVariable(description='Case Subject/Description and any additional conversation context.')
        public String caseContext;
        @InvocableVariable(description='Ranked code/config snippets returned by Search Org Code For Case.')
        public String codeMatchContext;
        @InvocableVariable(description='Recent Apex debug log summary returned by Fetch Recent Apex Debug Logs.')
        public String logContext;
    }

    public class Response {
        @InvocableVariable(description='True if the model returned a parsed diagnosis.')
        public Boolean found = false;
        @InvocableVariable(description='Root cause hypothesis returned by the model.')
        public String rootCauseHypothesis;
        @InvocableVariable(description='Suggested fix returned by the model.')
        public String suggestedFix;
        @InvocableVariable(description='Confidence in the diagnosis, 0.0-1.0.')
        public Decimal confidence;
        @InvocableVariable(description='Specific components or log lines cited as evidence, one per line.')
        public String evidenceReferences;
        @InvocableVariable(description='Automation eligibility - one of: Safe to automate, Human required.')
        public String automationEligibility;
        @InvocableVariable(description='Error detail if a diagnosis could not be produced. Blank on success.')
        public String errorMessage;
    }

    @InvocableMethod(
        label='Diagnose Case With AI'
        description='Sends Case, code-match, and log context to a Salesforce-hosted LLM via the Models API and returns a structured root-cause diagnosis for developer handoff.'
        category='Case Management'
    )
    public static List<Response> diagnose(List<Request> requests) {
        List<Response> responses = new List<Response>();
        if (requests == null) {
            return responses;
        }
        for (Request request : requests) {
            responses.add(diagnoseForRequest(request));
        }
        flushFailureLogs();
        return responses;
    }

    private static Response diagnoseForRequest(Request request) {
        Response response = new Response();
        if (request == null || request.caseId == null) {
            response.errorMessage = 'No Case Id was provided, so no diagnosis could be requested.';
            return response;
        }

        String rawContent = generateDiagnosisText(buildUserMessage(request), request.caseId);
        if (rawContent == null) {
            response.errorMessage = 'Models API diagnosis request failed - see ProblemAnalyzerLog for details.';
            return response;
        }

        Map<String, Object> diagnosis = parseDiagnosisJson(rawContent, request.caseId);
        if (diagnosis == null) {
            response.errorMessage = 'Model response could not be parsed as a diagnosis - see ProblemAnalyzerLog for details.';
            return response;
        }

        response.found = true;
        response.rootCauseHypothesis = (String) diagnosis.get('rootCauseHypothesis');
        response.suggestedFix = (String) diagnosis.get('suggestedFix');
        response.confidence = toDecimal(diagnosis.get('confidence'));
        response.evidenceReferences = joinIfList(diagnosis.get('evidenceReferences'));
        response.automationEligibility = (String) diagnosis.get('automationEligibility');
        return response;
    }

    private static String buildUserMessage(Request request) {
        List<String> sections = new List<String>();
        sections.add('Case context:\n' + safeStr(request.caseContext));
        if (String.isNotBlank(request.codeMatchContext)) {
            sections.add('Matching org code/config found:\n' + request.codeMatchContext);
        }
        if (String.isNotBlank(request.logContext)) {
            sections.add('Recent Apex debug log excerpts:\n' + request.logContext);
        }
        return String.join(sections, '\n\n');
    }

    private static String generateDiagnosisText(String userMessage, Id caseId) {
        aiplatform.ModelsAPI.createChatGenerations_Request request = new aiplatform.ModelsAPI.createChatGenerations_Request();
        request.modelName = MODEL_API_NAME;

        aiplatform.ModelsAPI_ChatGenerationsRequest requestBody = new aiplatform.ModelsAPI_ChatGenerationsRequest();

        aiplatform.ModelsAPI_ChatMessageRequest systemMessage = new aiplatform.ModelsAPI_ChatMessageRequest();
        systemMessage.role = 'system';
        systemMessage.content = SYSTEM_INSTRUCTIONS;

        aiplatform.ModelsAPI_ChatMessageRequest userMessageRequest = new aiplatform.ModelsAPI_ChatMessageRequest();
        userMessageRequest.role = 'user';
        userMessageRequest.content = userMessage;

        requestBody.messages = new List<aiplatform.ModelsAPI_ChatMessageRequest>{ systemMessage, userMessageRequest };
        request.body = requestBody;

        try {
            aiplatform.ModelsAPI modelsAPI = new aiplatform.ModelsAPI();
            aiplatform.ModelsAPI.createChatGenerations_Response result = modelsAPI.createChatGenerations(request);
            if (result?.Code200?.generationDetails?.generations == null || result.Code200.generationDetails.generations.isEmpty()) {
                logFailure('Models API returned no generated text diagnosing Case ' + caseId + '.');
                return null;
            }
            return result.Code200.generationDetails.generations[0].content;
        } catch (aiplatform.ModelsAPI.createChatGenerations_ResponseException e) {
            logFailure('Models API request failed diagnosing Case ' + caseId +
                ': response code ' + e.responseCode + ' - ' + e.getMessage());
        } catch (Exception e) {
            logFailure('Models API call failed diagnosing Case ' + caseId +
                ': ' + e.getMessage() + ' at line ' + e.getLineNumber());
        }
        return null;
    }

    private static Map<String, Object> parseDiagnosisJson(String rawContent, Id caseId) {
        String jsonText = stripCodeFence(rawContent);
        try {
            return (Map<String, Object>) JSON.deserializeUntyped(jsonText);
        } catch (Exception e) {
            logFailure('Failed to parse model diagnosis JSON for Case ' + caseId +
                ': ' + e.getMessage() + '. Raw content: ' + truncate(rawContent, 1000));
            return null;
        }
    }

    private static String stripCodeFence(String text) {
        String trimmed = text.trim();
        if (trimmed.startsWith('```')) {
            Integer firstNewline = trimmed.indexOf('\n');
            Integer lastFence = trimmed.lastIndexOf('```');
            if (firstNewline > -1 && lastFence > firstNewline) {
                trimmed = trimmed.substring(firstNewline + 1, lastFence).trim();
            }
        }
        return trimmed;
    }

    private static Decimal toDecimal(Object value) {
        if (value == null) {
            return null;
        }
        try {
            return Decimal.valueOf(String.valueOf(value));
        } catch (Exception e) {
            return null;
        }
    }

    private static String joinIfList(Object value) {
        if (value == null) {
            return null;
        }
        if (value instanceof List<Object>) {
            List<String> parts = new List<String>();
            for (Object item : (List<Object>) value) {
                parts.add(String.valueOf(item));
            }
            return String.join(parts, '\n');
        }
        return String.valueOf(value);
    }

    private static void logFailure(String message) {
        pendingFailureLogs.add(new ProblemAnalyzerLog__c(Error_Message__c = truncate(message, 32768)));
    }

    private static void flushFailureLogs() {
        if (pendingFailureLogs.isEmpty()) {
            return;
        }
        try {
            Database.insert(pendingFailureLogs, false);
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'DeveloperSupportAiDiagnosis: failed to write failure logs - ' + e.getMessage());
        }
        pendingFailureLogs.clear();
    }

    private static String safeStr(String s) {
        return s == null ? '' : s;
    }

    private static String truncate(String s, Integer maxLen) {
        if (s == null) {
            return null;
        }
        return s.length() > maxLen ? s.substring(0, maxLen) : s;
    }

    private static final String SYSTEM_INSTRUCTIONS =
        'You are a Salesforce developer-support diagnosis assistant. Given a support Case ' +
        'context, matching org code/config snippets, and recent Apex debug log excerpts, ' +
        'respond with ONLY a single valid JSON object (no markdown, no commentary, no code fences) ' +
        'with exactly these keys: "rootCauseHypothesis" (string), "suggestedFix" (string), ' +
        '"confidence" (number between 0.0 and 1.0), "evidenceReferences" (array of strings citing ' +
        'the specific components or log lines used), and "automationEligibility" (string, exactly ' +
        '"Safe to automate" or "Human required"). If the evidence is insufficient to form a ' +
        'confident hypothesis, say so in rootCauseHypothesis, set confidence low, and set ' +
        'automationEligibility to "Human required".';
}