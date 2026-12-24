/**
 * Extracts keywords from a Case's Subject/Description/intake fields and
 * searches real org metadata for matching code/config, so the developer
 * gets ranked, real snippets instead of a guessed component list.
 * Apex class, Apex trigger, and Flow search run on plain Apex SOQL
 * (ApexClass/ApexTrigger/FlowDefinitionView are natively queryable - no
 * callout, no external auth needed), so they work unconditionally. LWC
 * component search still requires the Tooling API (LightningComponentBundle/
 * LightningComponentResource are not queryable via native SOQL) and calls
 * out through the Tooling_API_Self_Callout Named Credential; when that
 * credential isn't usable, LWC results are explicitly marked unavailable
 * rather than silently folded into "no matches found" - the Apex/Trigger/
 * Flow evidence above it is still real and still returned.
 */
public with sharing class DeveloperSupportCodeSearchAction {
    private static final String NAMED_CREDENTIAL_ENDPOINT = 'callout:Tooling_API_Self_Callout';
    private static final String TOOLING_API_VERSION = 'v67.0';
    private static final Integer MAX_KEYWORDS_SEARCHED = 8;
    private static final Integer MAX_SNIPPETS_RETURNED = 8;
    private static final Integer MAX_MATCHES_PER_KEYWORD = 10;
    private static final Integer MAX_TOTAL_CALLOUTS = 20;
    private static final Integer SNIPPET_CONTEXT_CHARS = 80;
    private static final Integer MIN_KEYWORD_LENGTH = 4;

    private static Integer calloutsMade = 0;
    private static Boolean lwcSearchFailed = false;
    private static List<ProblemAnalyzerLog__c> pendingFailureLogs = new List<ProblemAnalyzerLog__c>();

    public class Request {
        @InvocableVariable(required=true description='The Case Id whose Subject/Description should be used to search org code.')
        public Id caseId;
        @InvocableVariable(description='Optional extra keywords or context from the conversation to guide the search.')
        public String additionalContext;
    }

    public class Response {
        @InvocableVariable(description='True if at least one matching org component was found.')
        public Boolean found = false;
        @InvocableVariable(description='Ranked list of matching components and code snippets, most relevant first.')
        public String rankedSnippets;
        @InvocableVariable(description='Keywords extracted from the Case and used for the search.')
        public String searchKeywords;
        @InvocableVariable(description='Error detail if the search could not run or found nothing. Blank on a successful match.')
        public String errorMessage;
    }

    private class CodeMatch {
        String componentType;
        String componentName;
        String keyword;
        String snippet;
        Integer occurrences;
    }

    @InvocableMethod(
        label='Search Org Code For Case'
        description='Extracts keywords from a Case Subject/Description and searches Apex classes, Apex triggers, Flows, and LWC components for matching code, returning ranked snippets for developer diagnosis.'
        category='Case Management'
    )
    public static List<Response> search(List<Request> requests) {
        List<Response> responses = new List<Response>();
        if (requests == null) {
            return responses;
        }
        for (Request request : requests) {
            responses.add(searchForRequest(request));
        }
        flushFailureLogs();
        return responses;
    }

    private static Response searchForRequest(Request request) {
        Response response = new Response();
        if (request == null || request.caseId == null) {
            response.errorMessage = 'No Case Id was provided, so no code search could run.';
            return response;
        }

        Case supportCase = queryCase(request.caseId);
        if (supportCase == null) {
            response.errorMessage = 'Case not found or not accessible for Id: ' + request.caseId;
            return response;
        }

        Set<String> keywords = extractKeywords(supportCase, request.additionalContext);
        response.searchKeywords = String.join(new List<String>(keywords), ', ');
        if (keywords.isEmpty()) {
            response.errorMessage = 'No usable keywords could be extracted from the Case Subject/Description.';
            return response;
        }

        List<CodeMatch> matches = new List<CodeMatch>();
        Integer keywordsSearched = 0;
        for (String keyword : keywords) {
            if (keywordsSearched >= MAX_KEYWORDS_SEARCHED) {
                break;
            }
            matches.addAll(searchApexClasses(keyword, supportCase.Id));
            matches.addAll(searchApexTriggers(keyword, supportCase.Id));
            matches.addAll(searchFlows(keyword, supportCase.Id));
            if (calloutsMade < MAX_TOTAL_CALLOUTS) {
                matches.addAll(searchLwcComponents(keyword, supportCase.Id));
            }
            keywordsSearched++;
        }

        if (matches.isEmpty()) {
            response.found = false;
            response.errorMessage = lwcSearchFailed
                ? 'No matching Apex classes, triggers, or Flows found for the extracted keywords. LWC component search was unavailable (Tooling API access not configured) - not searched.'
                : 'No matching Apex classes, triggers, Flows, or LWC components found for the extracted keywords.';
            return response;
        }

        response.found = true;
        response.rankedSnippets = rankAndFormat(matches, safeStr(supportCase.Subject));
        if (lwcSearchFailed) {
            response.rankedSnippets += '\n\n[LWC component source search unavailable: Tooling API access is not currently configured for this org. ' +
                'The results above (Apex classes, triggers, Flows) are real org metadata; LWC source was not searched.]';
        }
        return response;
    }

    private static Case queryCase(Id caseId) {
        List<Case> cases = [
            SELECT Id, Subject, Description, Component__c, Issue_Category__c,
                Expected_Behavior__c, Actual_Behavior__c, Reproduction_Steps__c,
                Conversation_Summary__c
            FROM Case
            WHERE Id = :caseId
            WITH USER_MODE
            LIMIT 1
        ];
        return cases.isEmpty() ? null : cases[0];
    }

    private static Set<String> extractKeywords(Case supportCase, String additionalContext) {
        Set<String> keywords = new Set<String>();
        Set<String> stems = new Set<String>();
        String raw = safeStr(supportCase.Subject) + ' ' + safeStr(supportCase.Description) + ' '
            + safeStr((String) supportCase.get('Component__c')) + ' '
            + safeStr((String) supportCase.get('Issue_Category__c')) + ' '
            + safeStr((String) supportCase.get('Expected_Behavior__c')) + ' '
            + safeStr((String) supportCase.get('Actual_Behavior__c')) + ' '
            + safeStr((String) supportCase.get('Reproduction_Steps__c')) + ' '
            + safeStr((String) supportCase.get('Conversation_Summary__c')) + ' '
            + safeStr(additionalContext);
        raw = raw.replaceAll('[^a-zA-Z0-9_. ]', ' ');

        for (String word : raw.split('\\s+')) {
            // Sentence punctuation ("created.") must not let a stop word slip through.
            word = word.trim().removeEnd('.');
            if (word.length() < MIN_KEYWORD_LENGTH) {
                continue;
            }
            String lower = word.toLowerCase();
            if (STOP_WORDS.contains(lower)) {
                continue;
            }
            Boolean looksLikeIdentifier = word.contains('_') || (word.length() > MIN_KEYWORD_LENGTH && word != lower);
            // One keyword per word family ("create"/"created"/"creation") so variants
            // don't use up the search slots or inflate a component's score.
            // Plain words are searched by their root so "creat" also finds created/creation;
            // identifiers (CamelCase, snake_case) are kept exact.
            String wordStem = stem(lower);
            if ((looksLikeIdentifier || word.length() >= 6) && stems.add(wordStem)) {
                keywords.add(looksLikeIdentifier ? word : wordStem);
            }
        }
        return keywords;
    }

    private static String stem(String lowerWord) {
        for (String suffix : new List<String>{ 'ation', 'ing', 'ion', 'ed', 'es', 's', 'e' }) {
            if (lowerWord.endsWith(suffix) && lowerWord.length() - suffix.length() >= MIN_KEYWORD_LENGTH) {
                return lowerWord.removeEnd(suffix);
            }
        }
        return lowerWord;
    }

    // Cached once per transaction - ApexClass.Body/ApexTrigger.Body can be
    // SELECTed via SOQL but Salesforce rejects any WHERE filter on them
    // ("field 'Body' can not be filtered in a query call", confirmed at
    // runtime against this org). So each org's non-namespaced classes/
    // triggers are fetched once (unfiltered, small org = well within heap
    // limits) and matched against keywords in Apex memory instead.
    private static final Integer MAX_CACHED_COMPONENTS = 400;
    private static List<ApexClass> cachedApexClasses;
    private static List<ApexTrigger> cachedApexTriggers;

    private static List<ApexClass> getAllApexClasses() {
        if (cachedApexClasses == null) {
            // The diagnosis tooling's own classes mention case/create/error words
            // constantly, so they would otherwise be reported as "affected" on every Case.
            cachedApexClasses = [
                SELECT Id, Name, Body FROM ApexClass
                WHERE NamespacePrefix = null
                    AND (NOT Name LIKE 'DeveloperSupport%')
                    AND Name != 'InvestigateCaseService'
                ORDER BY LastModifiedDate DESC
                LIMIT :MAX_CACHED_COMPONENTS
            ];
        }
        return cachedApexClasses;
    }

    private static List<ApexTrigger> getAllApexTriggers() {
        if (cachedApexTriggers == null) {
            cachedApexTriggers = [
                SELECT Id, Name, Body FROM ApexTrigger
                WHERE NamespacePrefix = null
                ORDER BY Name
                LIMIT :MAX_CACHED_COMPONENTS
            ];
        }
        return cachedApexTriggers;
    }

    /**
     * Native SOQL - ApexClass.Body is directly queryable from Apex with no
     * callout, so this always works regardless of Tooling API credential
     * availability. The keyword match itself happens in Apex memory (see
     * getAllApexClasses) since Body can't be used in a WHERE clause.
     */
    private static List<CodeMatch> searchApexClasses(String keyword, Id caseId) {
        List<CodeMatch> matches = new List<CodeMatch>();
        try {
            for (ApexClass ac : getAllApexClasses()) {
                if (ac.Body == null || ac.Body.indexOfIgnoreCase(keyword) < 0) {
                    continue;
                }
                CodeMatch match = new CodeMatch();
                match.componentType = 'ApexClass';
                match.componentName = ac.Name;
                match.keyword = keyword;
                match.snippet = extractSnippet(ac.Body, keyword);
                match.occurrences = countOccurrences(ac.Body, keyword);
                matches.add(match);
                if (matches.size() >= MAX_MATCHES_PER_KEYWORD) {
                    break;
                }
            }
        } catch (Exception e) {
            logFailure('Native search of ApexClass bodies failed for keyword "' + keyword + '" (Case ' + caseId + '): ' + e.getMessage());
        }
        return matches;
    }

    /**
     * Native SOQL - ApexTrigger.Body, same approach as searchApexClasses.
     */
    private static List<CodeMatch> searchApexTriggers(String keyword, Id caseId) {
        List<CodeMatch> matches = new List<CodeMatch>();
        try {
            for (ApexTrigger at : getAllApexTriggers()) {
                if (at.Body == null || at.Body.indexOfIgnoreCase(keyword) < 0) {
                    continue;
                }
                CodeMatch match = new CodeMatch();
                match.componentType = 'ApexTrigger';
                match.componentName = at.Name;
                match.keyword = keyword;
                match.snippet = extractSnippet(at.Body, keyword);
                match.occurrences = countOccurrences(at.Body, keyword);
                matches.add(match);
                if (matches.size() >= MAX_MATCHES_PER_KEYWORD) {
                    break;
                }
            }
        } catch (Exception e) {
            logFailure('Native search of ApexTrigger bodies failed for keyword "' + keyword + '" (Case ' + caseId + '): ' + e.getMessage());
        }
        return matches;
    }

    /**
     * Native SOQL - FlowDefinitionView (a standard, non-Tooling object)
     * exposes real Flow ApiName/Label/ProcessType/Description with no
     * callout. No Apex-callable way to search Flow XML logic itself
     * (that IS Tooling-API-only), so this matches on name/label/description
     * rather than the Flow's internal elements.
     */
    private static List<CodeMatch> searchFlows(String keyword, Id caseId) {
        List<CodeMatch> matches = new List<CodeMatch>();
        // FlowDefinitionView doesn't support disjunctions (OR) in SOQL, so each
        // field is searched with its own query and results are merged/deduped.
        Set<String> seenApiNames = new Set<String>();
        for (String fieldName : new List<String>{ 'ApiName', 'Label', 'Description' }) {
            try {
                String soql = 'SELECT ApiName, Label, ProcessType, IsActive, Description FROM FlowDefinitionView ' +
                    'WHERE ' + fieldName + ' LIKE \'%' + String.escapeSingleQuotes(keyword) + '%\' LIMIT 5';
                for (SObject row : Database.query(soql)) {
                    String apiName = (String) row.get('ApiName');
                    if (seenApiNames.contains(apiName)) {
                        continue;
                    }
                    seenApiNames.add(apiName);
                    CodeMatch match = new CodeMatch();
                    match.componentType = 'Flow';
                    match.componentName = apiName;
                    match.keyword = keyword;
                    match.occurrences = 1;
                    match.snippet = 'Label: ' + row.get('Label') + ', Type: ' + row.get('ProcessType') +
                        ', Active: ' + row.get('IsActive') +
                        (row.get('Description') != null ? ', Description: ' + row.get('Description') : '');
                    matches.add(match);
                }
            } catch (Exception e) {
                logFailure('Native SOQL search of FlowDefinitionView.' + fieldName + ' failed for keyword "' + keyword + '" (Case ' + caseId + '): ' + e.getMessage());
            }
        }
        return matches;
    }

    /**
     * LightningComponentBundle/LightningComponentResource are Tooling-API-only
     * entities - not queryable via native Apex SOQL - so this remains the one
     * search that requires the Named Credential callout. Any failure here
     * sets lwcSearchFailed so the caller can label LWC evidence as
     * unavailable instead of conflating it with "no match found".
     */
    private static List<CodeMatch> searchLwcComponents(String keyword, Id caseId) {
        List<CodeMatch> matches = new List<CodeMatch>();

        String bundleSoql = 'SELECT Id, DeveloperName FROM LightningComponentBundle ' +
            'WHERE DeveloperName LIKE \'%' + String.escapeSingleQuotes(keyword) + '%\' LIMIT 5';
        String bundleBody = toolingApiQuery(bundleSoql, caseId);
        if (bundleBody != null) {
            for (Map<String, Object> record : parseToolingRecords(bundleBody)) {
                CodeMatch match = new CodeMatch();
                match.componentType = 'LWC';
                match.componentName = (String) record.get('DeveloperName');
                match.keyword = keyword;
                match.snippet = 'Component name matches keyword "' + keyword + '".';
                match.occurrences = 1;
                matches.add(match);
            }
        }

        if (calloutsMade >= MAX_TOTAL_CALLOUTS) {
            return matches;
        }

        String resourceSoql = 'SELECT Id, FilePath, Source FROM LightningComponentResource ' +
            'WHERE Source LIKE \'%' + String.escapeSingleQuotes(keyword) + '%\' LIMIT 5';
        String resourceBody = toolingApiQuery(resourceSoql, caseId);
        if (resourceBody != null) {
            for (Map<String, Object> record : parseToolingRecords(resourceBody)) {
                String source = (String) record.get('Source');
                if (source == null) {
                    continue;
                }
                CodeMatch match = new CodeMatch();
                match.componentType = 'LWC';
                match.componentName = (String) record.get('FilePath');
                match.keyword = keyword;
                match.snippet = extractSnippet(source, keyword);
                match.occurrences = countOccurrences(source, keyword);
                matches.add(match);
            }
        }
        return matches;
    }

    private static String toolingApiQuery(String soql, Id caseId) {
        if (calloutsMade >= MAX_TOTAL_CALLOUTS) {
            return null;
        }
        calloutsMade++;

        HttpRequest req = new HttpRequest();
        req.setEndpoint(NAMED_CREDENTIAL_ENDPOINT + '/services/data/' + TOOLING_API_VERSION +
            '/tooling/query/?q=' + EncodingUtil.urlEncode(soql, 'UTF-8'));
        req.setMethod('GET');
        req.setTimeout(15000);

        try {
            HttpResponse res = new Http().send(req);
            if (res.getStatusCode() == 200) {
                return res.getBody();
            }
            lwcSearchFailed = true;
            logFailure('Tooling API returned status ' + res.getStatusCode() +
                ' searching LWC code for Case ' + caseId + '. Body: ' + truncate(res.getBody(), 500));
        } catch (Exception e) {
            lwcSearchFailed = true;
            logFailure('Tooling API callout failed searching LWC code for Case ' + caseId +
                ': ' + e.getMessage() + ' at line ' + e.getLineNumber());
        }
        return null;
    }

    private static List<Map<String, Object>> parseToolingRecords(String jsonBody) {
        List<Map<String, Object>> result = new List<Map<String, Object>>();
        try {
            Map<String, Object> parsed = (Map<String, Object>) JSON.deserializeUntyped(jsonBody);
            List<Object> records = (List<Object>) parsed.get('records');
            if (records == null) {
                return result;
            }
            for (Object record : records) {
                result.add((Map<String, Object>) record);
            }
        } catch (Exception e) {
            logFailure('Failed to parse Tooling API response: ' + e.getMessage());
        }
        return result;
    }

    /**
     * One line per component, strongest first. A component touching several
     * different Case keywords is far more likely to be the real culprit than
     * one that repeats a single generic word many times, so the score is:
     * 10 per distinct keyword matched, +5 per keyword that also appears in the
     * Case Subject, +8 when a keyword is part of the component name itself,
     * and up to +5 for raw occurrence count as a tie-breaker.
     */
    private static String rankAndFormat(List<CodeMatch> matches, String subject) {
        Map<String, RankedComponent> rankedByKey = new Map<String, RankedComponent>();
        for (CodeMatch match : matches) {
            String key = match.componentType + ':' + match.componentName;
            RankedComponent ranked = rankedByKey.get(key);
            if (ranked == null) {
                ranked = new RankedComponent();
                ranked.bestMatch = match;
                rankedByKey.put(key, ranked);
            }
            if (ranked.keywords.add(stem(match.keyword.toLowerCase()))) {
                ranked.matchedWords.add(match.keyword);
                ranked.score += 10;
                if (subject.containsIgnoreCase(match.keyword)) {
                    ranked.score += 5;
                }
                if (match.componentName.containsIgnoreCase(match.keyword)) {
                    ranked.score += 8;
                }
            }
            ranked.totalOccurrences += match.occurrences;
            if (match.occurrences > ranked.bestMatch.occurrences) {
                ranked.bestMatch = match;
            }
        }

        List<RankedComponent> sorted = rankedByKey.values();
        for (RankedComponent ranked : sorted) {
            ranked.score += Math.min(ranked.totalOccurrences, 5);
        }
        sorted.sort(new RankedComponentComparator());

        List<String> lines = new List<String>();
        for (RankedComponent ranked : sorted) {
            if (lines.size() >= MAX_SNIPPETS_RETURNED) {
                break;
            }
            CodeMatch best = ranked.bestMatch;
            lines.add((lines.size() + 1) + '. [' + best.componentType + '] ' + best.componentName +
                ' (matched "' + String.join(ranked.matchedWords, '", "') + '", ' +
                ranked.totalOccurrences + ' occurrence(s), score ' + ranked.score + '): ' + best.snippet);
        }
        return String.join(lines, '\n');
    }

    private class RankedComponent {
        CodeMatch bestMatch;
        Set<String> keywords = new Set<String>();
        List<String> matchedWords = new List<String>();
        Integer totalOccurrences = 0;
        Integer score = 0;
    }

    private class RankedComponentComparator implements Comparator<RankedComponent> {
        public Integer compare(RankedComponent a, RankedComponent b) {
            return b.score - a.score;
        }
    }

    private static String extractSnippet(String body, String keyword) {
        Integer idx = body.indexOfIgnoreCase(keyword);
        if (idx < 0) {
            return '(match found, no inline snippet available)';
        }
        Integer start = Math.max(0, idx - SNIPPET_CONTEXT_CHARS);
        Integer endIdx = Math.min(body.length(), idx + keyword.length() + SNIPPET_CONTEXT_CHARS);
        String snippet = body.substring(start, endIdx).replaceAll('\\s+', ' ').trim();
        if (start > 0) {
            snippet = '...' + snippet;
        }
        if (endIdx < body.length()) {
            snippet += '...';
        }
        return snippet;
    }

    private static Integer countOccurrences(String body, String keyword) {
        Integer count = 0;
        Integer idx = body.indexOfIgnoreCase(keyword);
        while (idx >= 0) {
            count++;
            idx = body.indexOfIgnoreCase(keyword, idx + keyword.length());
        }
        return count;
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
            System.debug(LoggingLevel.ERROR, 'DeveloperSupportCodeSearchAction: failed to write failure logs - ' + e.getMessage());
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

    private static final Set<String> STOP_WORDS = new Set<String>{
        'the', 'and', 'for', 'are', 'but', 'not', 'you', 'all', 'any', 'can', 'had', 'her', 'was', 'one',
        'our', 'out', 'has', 'his', 'how', 'its', 'may', 'new', 'now', 'old', 'see', 'way', 'who',
        'did', 'get', 'got', 'let', 'say', 'she', 'too', 'use', 'with', 'this', 'that', 'have', 'from',
        'they', 'been', 'call', 'come', 'each', 'make', 'like', 'long', 'look', 'many', 'most', 'over',
        'such', 'take', 'than', 'them', 'then', 'some', 'what', 'when', 'will', 'more', 'also', 'back',
        'case', 'into', 'just', 'only', 'very', 'well', 'work', 'does', 'done', 'here', 'help', 'need',
        'want', 'user', 'data', 'page', 'test', 'same', 'able', 'info', 'keep', 'much', 'must', 'seem',
        'sure', 'tell', 'went', 'were', 'your', 'about', 'after', 'again', 'being', 'could', 'every',
        'first', 'found', 'great', 'issue', 'other', 'their', 'these', 'thing', 'those', 'under',
        'where', 'which', 'while', 'would', 'should', 'please', 'having', 'still', 'there', 'error',
        'cannot', 'problem',
        // Generic support-conversation words: they appear in almost every Case and in
        // many class comments, so matching on them ranks unrelated code as "affected".
        'customer', 'customers', 'reported', 'report', 'requested',
        'request', 'trying', 'process', 'complete', 'completed', 'working', 'unable', 'immediate',
        'without', 'further', 'troubleshooting', 'support', 'submit', 'submitted', 'system', 'update',
        'updated', 'button', 'screen', 'failed', 'failing', 'failure', 'happens', 'happened', 'getting',
        'showing', 'record', 'records', 'message', 'always', 'sometimes', 'anything', 'nothing',
        'receive', 'received', 'correct', 'correctly', 'properly', 'expected', 'actual', 'behavior',
        'conversation', 'summary', 'response', 'stuck', 'agent',
        // Picklist placeholder values copied into the search text from Case fields.
        'unknown', 'medium', 'other'
    };
}