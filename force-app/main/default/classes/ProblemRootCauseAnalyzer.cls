/**
 * Generates human-reviewable root-cause and resolution drafts for new Problems.
 * The model call is asynchronous so Problem creation is never blocked by a callout.
 */
public with sharing class ProblemRootCauseAnalyzer implements Queueable, Database.AllowsCallouts {
    private static final String PROMPT_TEMPLATE_DEV_NAME = 'ProblemRootCauseDraft';
    private static final Integer MAX_CASES_PER_PROBLEM = 20;
    @TestVisible private static ModelGateway testGateway;
    private final Set<Id> problemIds;

    public ProblemRootCauseAnalyzer(Set<Id> problemIds) {
        this.problemIds = problemIds == null ? new Set<Id>() : problemIds.clone();
    }

    public static void enqueue(Set<Id> problemIds) {
        if (problemIds != null && !problemIds.isEmpty()) {
            System.enqueueJob(new ProblemRootCauseAnalyzer(problemIds));
        }
    }

    public void execute(QueueableContext context) {
        if (problemIds.isEmpty()) {
            return;
        }

        Map<Id, Set<Id>> caseIdsByProblemId = new Map<Id, Set<Id>>();
        for (CaseRelatedIssue link : [
            SELECT RelatedIssueId, CaseId
            FROM CaseRelatedIssue
            WHERE RelatedEntityType = 'Problem'
              AND RelatedIssueId IN :problemIds
        ]) {
            if (!caseIdsByProblemId.containsKey(link.RelatedIssueId)) {
                caseIdsByProblemId.put(link.RelatedIssueId, new Set<Id>());
            }
            if (caseIdsByProblemId.get(link.RelatedIssueId).size() < MAX_CASES_PER_PROBLEM) {
                caseIdsByProblemId.get(link.RelatedIssueId).add(link.CaseId);
            }
        }

        Set<Id> caseIds = new Set<Id>();
        for (Set<Id> linkedCaseIds : caseIdsByProblemId.values()) {
            caseIds.addAll(linkedCaseIds);
        }

        Map<Id, Case> casesById = new Map<Id, Case>();
        if (!caseIds.isEmpty()) {
            casesById = new Map<Id, Case>([
                SELECT Id, Subject, Description, Feature__c, Error_Type__c
                FROM Case
                WHERE Id IN :caseIds
            ]);
        }

        Map<Id, List<Case>> casesByProblemId = new Map<Id, List<Case>>();
        for (Id problemId : caseIdsByProblemId.keySet()) {
            List<Case> linkedCases = new List<Case>();
            for (Id caseId : caseIdsByProblemId.get(problemId)) {
                if (casesById.containsKey(caseId)) {
                    linkedCases.add(casesById.get(caseId));
                }
            }
            casesByProblemId.put(problemId, linkedCases);
        }

        Map<Id, Problem> problemsById = new Map<Id, Problem>([
            SELECT Id, Status
            FROM Problem
            WHERE Id IN :problemIds
        ]);
        List<Problem> updates = new List<Problem>();

        for (Id problemId : problemsById.keySet()) {
            try {
                Draft draft = requestDraft(casesByProblemId.get(problemId));
                if (draft != null && draft.rootCause != null && draft.resolution != null) {
                    Problem problem = problemsById.get(problemId);
                    problem.RootCauseSummary = draft.rootCause;
                    problem.ResolutionSummary = draft.resolution;
                    updates.add(problem);
                }
            } catch (Exception ex) {
                logFailure(problemId, ex);
            }
        }

        if (!updates.isEmpty()) {
            Database.SaveResult[] results = Database.update(updates, false);
            for (Integer index = 0; index < results.size(); index++) {
                if (!results[index].isSuccess()) {
                    List<String> errorMessages = new List<String>();
                    for (Database.Error err : results[index].getErrors()) {
                        errorMessages.add(err.getMessage());
                    }
                    logFailure(updates[index].Id, String.join(errorMessages, '; '));
                }
            }
        }
    }

    private static Draft requestDraft(List<Case> cases) {
        if (cases == null || cases.isEmpty()) {
            return null;
        }
        ModelGateway gateway = testGateway == null ? new ConnectApiModelGateway() : testGateway;
        return gateway.generate(cases);
    }

    @TestVisible
    private static Draft parseDraft(String prompt) {
        Map<String, Object> result = (Map<String, Object>) JSON.deserializeUntyped(prompt);
        Draft draft = new Draft();
        draft.rootCause = (String) result.get('rootCause');
        draft.resolution = (String) result.get('resolution');
        return draft;
    }

    private static void logFailure(Id problemId, Exception ex) {
        logFailure(problemId, ex.getMessage() + ' at line ' + ex.getLineNumber(), ex.getStackTraceString());
    }

    private static void logFailure(Id problemId, String message) {
        logFailure(problemId, message, null);
    }

    private static void logFailure(Id problemId, String message, String stackTrace) {
        Database.insert(new ProblemAnalyzerLog__c(
            Problem__c = problemId,
            Error_Message__c = message,
            Stack_Trace__c = stackTrace
        ), false);
    }

    public interface ModelGateway {
        Draft generate(List<Case> cases);
    }

    private class ConnectApiModelGateway implements ModelGateway {
        public Draft generate(List<Case> cases) {
            ConnectApi.EinsteinPromptTemplateGenerationsInput input = new ConnectApi.EinsteinPromptTemplateGenerationsInput();
            input.isPreview = false;
            input.citationMode = 'off';
            input.additionalConfig = new ConnectApi.EinsteinLlmAdditionalConfigInput();
            input.additionalConfig.applicationName = 'PromptTemplateGenerationsInvocable';
            ConnectApi.WrappedValue caseContext = new ConnectApi.WrappedValue();
            caseContext.value = JSON.serialize(cases);
            input.inputParams = new Map<String, ConnectApi.WrappedValue>{ 'Input:CaseContext' => caseContext };
            ConnectApi.EinsteinPromptTemplateGenerationsRepresentation output =
                ConnectApi.EinsteinLLM.generateMessagesForPromptTemplate(PROMPT_TEMPLATE_DEV_NAME, input);
            if (output == null || output.generations == null || output.generations.isEmpty()
                || String.isBlank(output.generations[0].text)) {
                throw new CalloutException('Prompt Template returned no generated response.');
            }
            return parseDraft(output.generations[0].text);
        }
    }

    public class Draft {
        public String rootCause;
        public String resolution;
    }
}