/**
 * Detects recurring bug patterns by grouping Cases on Feature/Error Type, auto-creating
 * Problem records once a threshold is met. Also exposes a real-time invocable action,
 * Find Similar Problem, so a single newly-reported Case can be checked against already-open
 * Problems (and linked to one) at report time, without waiting for the next scheduled run.
 * Runs without sharing because the scheduled scan and the agent-facing action both need to
 * see all Case/Problem records regardless of the running user's sharing access.
 */
public without sharing class BugPatternProblemDetector implements Schedulable {

    public static final Integer MIN_CASE_COUNT = 3;
    public static final Integer LOOKBACK_DAYS = 30;

    public void execute(SchedulableContext ctx) {
        run();
    }

    public static void run() {
        DateTime windowStart = DateTime.now().addDays(-LOOKBACK_DAYS);

        Set<Id> linkedCaseIds = new Set<Id>();
        for (CaseRelatedIssue cri : [
            SELECT CaseId FROM CaseRelatedIssue WHERE RelatedEntityType = 'Problem'
        ]) {
            linkedCaseIds.add(cri.CaseId);
        }

        List<Case> candidates = [
            SELECT Id, Feature__c, Error_Type__c, Priority, CreatedDate
            FROM Case
            WHERE Feature__c != null
              AND Error_Type__c != null
              AND CreatedDate >= :windowStart
              AND Id NOT IN :linkedCaseIds
        ];

        if (candidates.isEmpty()) {
            return;
        }

        Map<String, List<Case>> groupedCases = new Map<String, List<Case>>();
        for (Case c : candidates) {
            String key = buildKey(c.Feature__c, c.Error_Type__c);
            if (!groupedCases.containsKey(key)) {
                groupedCases.put(key, new List<Case>());
            }
            groupedCases.get(key).add(c);
        }

        Map<String, Problem> existingOpenProblems = new Map<String, Problem>();
        for (Problem p : [
            SELECT Id, Feature__c, Error_Type__c, Case_Count__c, Last_Case_Date__c, Priority
            FROM Problem
            WHERE Feature__c != null
              AND Error_Type__c != null
              AND Status NOT IN ('Resolved', 'Closed')
        ]) {
            existingOpenProblems.put(buildKey(p.Feature__c, p.Error_Type__c), p);
        }

        Map<String, Problem> problemsToInsert = new Map<String, Problem>();
        List<Problem> problemsToUpdate = new List<Problem>();
        List<CaseRelatedIssue> linksToInsert = new List<CaseRelatedIssue>();

        for (String key : groupedCases.keySet()) {
            List<Case> groupCases = groupedCases.get(key);
            List<String> parts = key.split('\\|\\|');
            String feature = parts[0];
            String errorType = parts[1];

            DateTime minDate = groupCases[0].CreatedDate;
            DateTime maxDate = groupCases[0].CreatedDate;
            String highestPriority = 'Low';
            for (Case c : groupCases) {
                if (c.CreatedDate < minDate) {
                    minDate = c.CreatedDate;
                }
                if (c.CreatedDate > maxDate) {
                    maxDate = c.CreatedDate;
                }
                highestPriority = higherPriority(highestPriority, c.Priority);
            }

            if (existingOpenProblems.containsKey(key)) {
                Problem existing = existingOpenProblems.get(key);
                existing.Case_Count__c = (existing.Case_Count__c == null ? 0 : existing.Case_Count__c) + groupCases.size();
                if (existing.Last_Case_Date__c == null || maxDate > existing.Last_Case_Date__c) {
                    existing.Last_Case_Date__c = maxDate;
                }
                existing.Priority = higherProblemPriority(existing.Priority, mapPriority(highestPriority));
                problemsToUpdate.add(existing);

                for (Case c : groupCases) {
                    linksToInsert.add(newLink(c.Id, existing.Id));
                }
            } else if (groupCases.size() >= MIN_CASE_COUNT) {
                Problem p = new Problem();
                p.Subject = feature + ' - ' + errorType + ' (' + groupCases.size() + ' cases)';
                p.Description = groupCases.size() + ' cases reported for ' + feature + ' / ' + errorType +
                    ' between ' + minDate.format('yyyy-MM-dd') + ' and ' + maxDate.format('yyyy-MM-dd') + '.';
                p.Feature__c = feature;
                p.Error_Type__c = errorType;
                p.Case_Count__c = groupCases.size();
                p.First_Case_Date__c = minDate;
                p.Last_Case_Date__c = maxDate;
                p.Status = 'New';
                p.Priority = mapPriority(highestPriority);
                p.Auto_Detected__c = true;
                problemsToInsert.put(key, p);
            }
        }

        if (!problemsToUpdate.isEmpty()) {
            update problemsToUpdate;
        }

        if (!problemsToInsert.isEmpty()) {
            insert problemsToInsert.values();
            ProblemRootCauseAnalyzer.enqueue(new Map<Id, Problem>(problemsToInsert.values()).keySet());
            for (String key : problemsToInsert.keySet()) {
                Problem createdProblem = problemsToInsert.get(key);
                for (Case c : groupedCases.get(key)) {
                    linksToInsert.add(newLink(c.Id, createdProblem.Id));
                }
            }
        }

        if (!linksToInsert.isEmpty()) {
            insert linksToInsert;
        }
    }

    private static CaseRelatedIssue newLink(Id caseId, Id problemId) {
        CaseRelatedIssue link = new CaseRelatedIssue();
        link.CaseId = caseId;
        link.RelatedIssueId = problemId;
        link.RelationshipType = 'Root Cause';
        return link;
    }

    private static String buildKey(String feature, String errorType) {
        return feature + '||' + errorType;
    }

    /**
     * Real-time counterpart to the scheduled scan above: checks a single reported
     * Feature/Error Type combination against already-open Problems immediately, instead of
     * waiting for the next scheduled run, and links the reporting Case to any match found.
     */
    @InvocableMethod(
        label='Find Similar Problem'
        description='Checks whether an open Problem already exists for a reported Feature/Error Type combination, so a newly-reported issue can be matched against known issues in real time. When caseId is provided and a match is found, links that Case to the Problem.'
        category='Case Management'
    )
    public static List<SimilarProblemResult> findSimilarProblem(List<SimilarProblemRequest> requests) {
        List<SimilarProblemResult> results = new List<SimilarProblemResult>();
        if (requests == null || requests.isEmpty()) {
            return results;
        }

        Set<String> requestedKeys = new Set<String>();
        for (SimilarProblemRequest req : requests) {
            requestedKeys.add(buildKey(req.feature, req.errorType));
        }

        Map<String, Problem> openProblemsByKey = new Map<String, Problem>();
        for (Problem p : [
            SELECT Id, Subject, Status, Description, ResolutionSummary, Case_Count__c, Feature__c, Error_Type__c
            FROM Problem
            WHERE Status NOT IN ('Resolved', 'Closed')
        ]) {
            String key = buildKey(p.Feature__c, p.Error_Type__c);
            if (requestedKeys.contains(key)) {
                openProblemsByKey.put(key, p);
            }
        }

        Set<Id> caseIdsToCheck = new Set<Id>();
        for (SimilarProblemRequest req : requests) {
            if (req.caseId != null) {
                caseIdsToCheck.add(req.caseId);
            }
        }
        Set<Id> alreadyLinkedCaseIds = new Set<Id>();
        if (!caseIdsToCheck.isEmpty()) {
            for (CaseRelatedIssue existingLink : [
                SELECT CaseId
                FROM CaseRelatedIssue
                WHERE RelatedEntityType = 'Problem' AND CaseId IN :caseIdsToCheck
            ]) {
                alreadyLinkedCaseIds.add(existingLink.CaseId);
            }
        }

        List<CaseRelatedIssue> linksToInsert = new List<CaseRelatedIssue>();
        for (SimilarProblemRequest req : requests) {
            SimilarProblemResult result = new SimilarProblemResult();
            Problem match = openProblemsByKey.get(buildKey(req.feature, req.errorType));
            if (match != null) {
                result.hasMatch = true;
                result.problemId = match.Id;
                result.subject = match.Subject;
                result.status = match.Status;
                result.description = match.Description;
                result.resolutionSummary = match.ResolutionSummary;
                result.caseCount = match.Case_Count__c;
                if (req.caseId != null && !alreadyLinkedCaseIds.contains(req.caseId)) {
                    linksToInsert.add(newLink(req.caseId, match.Id));
                    alreadyLinkedCaseIds.add(req.caseId);
                }
            }
            results.add(result);
        }

        if (!linksToInsert.isEmpty()) {
            Database.SaveResult[] linkResults = Database.insert(linksToInsert, false);
            for (Integer i = 0; i < linkResults.size(); i++) {
                if (!linkResults[i].isSuccess()) {
                    List<String> errorMessages = new List<String>();
                    for (Database.Error err : linkResults[i].getErrors()) {
                        errorMessages.add(err.getMessage());
                    }
                    Database.insert(new ProblemAnalyzerLog__c(
                        Problem__c = linksToInsert[i].RelatedIssueId,
                        Error_Message__c = 'Failed to link Case ' + linksToInsert[i].CaseId + ' to Problem: ' + String.join(errorMessages, '; ')
                    ), false);
                }
            }
        }

        return results;
    }

    public class SimilarProblemRequest {
        @InvocableVariable(
            required=true
            description='The product feature or component this issue relates to. Must be exactly one of: Order Management, Delivery/Shipping, Reservation/Booking, Account & Password, Billing/Payment, Product/Service Quality, Voice Agent/IVR Experience, Other.'
        )
        public String feature;
        @InvocableVariable(
            required=true
            description='The type of error or issue reported. Must be exactly one of: Not Working/Broken, Delayed/Slow, Incorrect Information, Missing/Not Found, Access/Login Issue, Charged Incorrectly, Agent Misunderstood Request, Other.'
        )
        public String errorType;
        @InvocableVariable(
            description='Id of the Case just created for this report, if any. When provided and a matching open Problem is found, the Case is linked to that Problem.'
        )
        public Id caseId;
    }

    public class SimilarProblemResult {
        @InvocableVariable(description='True when an open Problem already exists for this Feature/Error Type combination.')
        public Boolean hasMatch = false;
        @InvocableVariable(description='Id of the matching open Problem, if any.')
        public Id problemId;
        @InvocableVariable(description='Subject of the matching Problem.')
        public String subject;
        @InvocableVariable(description='Status of the matching Problem.')
        public String status;
        @InvocableVariable(description='Description of the matching Problem.')
        public String description;
        @InvocableVariable(description='Drafted resolution summary for the matching Problem, if one has been generated yet.')
        public String resolutionSummary;
        @InvocableVariable(description='Number of Cases already linked to the matching Problem.')
        public Decimal caseCount;
    }

    private static String higherPriority(String current, String candidate) {
        Map<String, Integer> rank = new Map<String, Integer>{ 'Low' => 1, 'Medium' => 2, 'High' => 3, 'Critical' => 4 };
        Integer currentRank = rank.containsKey(current) ? rank.get(current) : 1;
        Integer candidateRank = rank.containsKey(candidate) ? rank.get(candidate) : 1;
        return candidateRank > currentRank ? candidate : current;
    }

    private static String higherProblemPriority(String current, String candidate) {
        Map<String, Integer> rank = new Map<String, Integer>{ 'Low' => 1, 'Moderate' => 2, 'High' => 3, 'Critical' => 4 };
        Integer currentRank = rank.containsKey(current) ? rank.get(current) : 1;
        Integer candidateRank = rank.containsKey(candidate) ? rank.get(candidate) : 1;
        return candidateRank > currentRank ? candidate : current;
    }

    private static String mapPriority(String casePriority) {
        if (casePriority == 'Medium') {
            return 'Moderate';
        }
        return casePriority;
    }

    public static String scheduleEveryFourHours() {
        String jobName = 'Bug Pattern Problem Detector - Every 4h';
        String cron = '0 0 0/4 * * ?';
        return System.schedule(jobName, cron, new BugPatternProblemDetector());
    }
}