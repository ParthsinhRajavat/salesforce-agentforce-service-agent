/**
 * Read-only lookup of currently active Problem records ("known issues") for customer-facing
 * self-service, so a customer can be told about an existing outage/defect before or instead
 * of filing a new Case for something already being tracked.
 */
public with sharing class KnownIssuesService {
    private static final Integer MAX_RESULTS = 5;

    @InvocableMethod(
        label='Get Known Issues'
        description='Returns currently active Problems (known issues), optionally filtered to a specific Feature/Component, most recently reported first. Use to tell a customer about an existing outage or defect before they report a new one.'
        category='Case Management'
    )
    public static List<KnownIssuesResult> getKnownIssues(List<KnownIssuesRequest> requests) {
        List<KnownIssuesResult> results = new List<KnownIssuesResult>();
        if (requests == null || requests.isEmpty()) {
            return results;
        }

        List<Problem> activeProblems = [
            SELECT Id, Subject, Status, Feature__c, Description, ResolutionSummary, Last_Case_Date__c
            FROM Problem
            WHERE Status NOT IN ('Resolved', 'Closed')
            ORDER BY Last_Case_Date__c DESC NULLS LAST
        ];

        for (KnownIssuesRequest req : requests) {
            KnownIssuesResult result = new KnownIssuesResult();
            List<String> matchedSummaries = new List<String>();
            for (Problem p : activeProblems) {
                if (matchedSummaries.size() >= MAX_RESULTS) {
                    break;
                }
                if (String.isNotBlank(req.feature) && req.feature != p.Feature__c) {
                    continue;
                }
                String summary = p.Subject + ' [' + p.Status + ', ' + p.Feature__c + ']: ' + p.Description;
                if (String.isNotBlank(p.ResolutionSummary)) {
                    summary += ' Resolution so far: ' + p.ResolutionSummary;
                }
                matchedSummaries.add(summary);
            }
            result.hasKnownIssues = !matchedSummaries.isEmpty();
            result.knownIssuesSummary = matchedSummaries.isEmpty() ? '' : String.join(matchedSummaries, '\n');
            results.add(result);
        }

        return results;
    }

    public class KnownIssuesRequest {
        @InvocableVariable(
            description='Optional Feature/Component to filter known issues to. Must be exactly one of: Order Management, Delivery/Shipping, Reservation/Booking, Account & Password, Billing/Payment, Product/Service Quality, Voice Agent/IVR Experience, Other. Leave blank to return the most recent active issues across all features.'
        )
        public String feature;
    }

    public class KnownIssuesResult {
        @InvocableVariable(description='True when at least one active known issue was found.')
        public Boolean hasKnownIssues = false;
        @InvocableVariable(description='Up to 5 currently active known issues, most recently reported first, one per line as "Subject [Status, Feature]: Description".')
        public String knownIssuesSummary;
    }
}