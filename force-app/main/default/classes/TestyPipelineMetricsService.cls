// Shared read-only data access for Testy's monitoring surfaces (the internal
// Testy Ops Console and the Coral Cloud AI Experience Cloud page), so both
// consoles derive pipeline counts and next steps from Case the same way.
// Without sharing: the Coral Cloud Experience Cloud page renders this for the
// Guest User, who has no record-level sharing access to Cases they don't own.
public without sharing class TestyPipelineMetricsService {
    private static final String STATUS_DEVELOPER_REVIEW = 'Developer Review';
    private static final String ELIGIBILITY_HUMAN_REQUIRED = 'Human required';
    private static final Integer ROW_LIMIT = 20;

    public class PipelineStats {
        @AuraEnabled public Integer casesCreated;
        @AuraEnabled public Integer routedToDeveloperSupport;
        @AuraEnabled public Integer diagnosed;
        @AuraEnabled public Integer resolved;
        @AuraEnabled public Integer escalated;
        @AuraEnabled public Integer diagnosedWithFix;
        @AuraEnabled public Integer escalatedForReview;
    }

    public class CaseRow {
        @AuraEnabled public Id id;
        @AuraEnabled public String caseNumber;
        @AuraEnabled public String subject;
        @AuraEnabled public String status;
        @AuraEnabled public String resolutionStatus;
        @AuraEnabled public String automationEligibility;
        @AuraEnabled public String suggestedFix;
        @AuraEnabled public String nextStep;
        @AuraEnabled public Datetime createdDate;
    }

    public class SessionRow {
        @AuraEnabled public Id id;
        @AuraEnabled public String summary;
        @AuraEnabled public String feature;
        @AuraEnabled public String caseNumber;
        @AuraEnabled public Boolean caseCreationFailed;
        @AuraEnabled public Datetime createdDate;
    }

    public static PipelineStats getPipelineStats() {
        PipelineStats stats = new PipelineStats();
        stats.casesCreated = [SELECT COUNT() FROM Case WITH USER_MODE];

        Map<String, Integer> byResolutionStatus = new Map<String, Integer>();
        for (AggregateResult ar : [
            SELECT Resolution_Status__c st, COUNT(Id) cnt
            FROM Case
            WITH USER_MODE
            GROUP BY Resolution_Status__c
        ]) {
            byResolutionStatus.put((String) ar.get('st'), (Integer) ar.get('cnt'));
        }

        Integer routed = 0;
        for (String key : byResolutionStatus.keySet()) {
            if (key != null) {
                routed += byResolutionStatus.get(key);
            }
        }
        stats.routedToDeveloperSupport = routed;
        stats.resolved = valueOrZero(byResolutionStatus, 'Agent Resolved');
        stats.escalated = valueOrZero(byResolutionStatus, STATUS_DEVELOPER_REVIEW);
        stats.diagnosed = stats.resolved + stats.escalated + valueOrZero(byResolutionStatus, 'Closed');

        Map<String, Integer> byEligibility = new Map<String, Integer>();
        for (AggregateResult ar : [
            SELECT Automation_Eligibility__c elig, COUNT(Id) cnt
            FROM Case
            WITH USER_MODE
            GROUP BY Automation_Eligibility__c
        ]) {
            byEligibility.put((String) ar.get('elig'), (Integer) ar.get('cnt'));
        }
        stats.diagnosedWithFix = valueOrZero(byEligibility, 'Safe to automate') + valueOrZero(byEligibility, 'Suggest only');
        stats.escalatedForReview = valueOrZero(byEligibility, ELIGIBILITY_HUMAN_REQUIRED);

        return stats;
    }

    private static Integer valueOrZero(Map<String, Integer> counts, String key) {
        return counts.containsKey(key) ? counts.get(key) : 0;
    }

    // panel: null (all recent), 'automation' (eligible for an automated fix), or 'developer' (escalated).
    public static List<CaseRow> getCases(String panel) {
        String whereClause = '';
        if (panel == 'automation') {
            whereClause = 'WHERE Automation_Eligibility__c IN (\'Safe to automate\', \'Suggest only\')';
        } else if (panel == 'developer') {
            whereClause = 'WHERE Resolution_Status__c = \'' + STATUS_DEVELOPER_REVIEW + '\'';
        }
        String query =
            'SELECT Id, CaseNumber, Subject, Status, Resolution_Status__c, Automation_Eligibility__c, Suggested_Fix__c, CreatedDate ' +
            'FROM Case ' + whereClause + ' ' +
            'WITH USER_MODE ' +
            'ORDER BY CreatedDate DESC ' +
            'LIMIT ' + ROW_LIMIT;

        List<CaseRow> rows = new List<CaseRow>();
        for (Case c : (List<Case>) Database.query(query)) {
            CaseRow row = new CaseRow();
            row.id = c.Id;
            row.caseNumber = c.CaseNumber;
            row.subject = c.Subject;
            row.status = c.Status;
            row.resolutionStatus = c.Resolution_Status__c;
            row.automationEligibility = c.Automation_Eligibility__c;
            row.suggestedFix = c.Suggested_Fix__c;
            row.nextStep = deriveNextStep(c.Resolution_Status__c, c.Automation_Eligibility__c);
            row.createdDate = c.CreatedDate;
            rows.add(row);
        }
        return rows;
    }

    // Mirrors the nextStep text DeveloperSupportCaseAction returns when it records a diagnosis.
    public static String deriveNextStep(String resolutionStatus, String automationEligibility) {
        if (resolutionStatus == null && automationEligibility == null) {
            return null;
        }
        return resolutionStatus == STATUS_DEVELOPER_REVIEW || automationEligibility == ELIGIBILITY_HUMAN_REQUIRED
            ? 'Developer review required before any remediation.'
            : 'Continue with the approved resolution workflow.';
    }

    // Summary__c is a Long Text Area, which SOQL cannot filter on directly, so the
    // null check happens here after querying a wider recent window.
    public static List<SessionRow> getRecentSessions() {
        List<SessionRow> rows = new List<SessionRow>();
        for (MessagingSession s : [
            SELECT Id, Summary__c, Feature__c, Case_Creation_Failed__c, CreatedDate, Case__r.CaseNumber
            FROM MessagingSession
            WITH USER_MODE
            ORDER BY CreatedDate DESC
            LIMIT 50
        ]) {
            if (String.isBlank(s.Summary__c)) {
                continue;
            }
            SessionRow row = new SessionRow();
            row.id = s.Id;
            row.summary = s.Summary__c;
            row.feature = s.Feature__c;
            row.caseCreationFailed = s.Case_Creation_Failed__c;
            row.caseNumber = s.Case__r != null ? s.Case__r.CaseNumber : null;
            row.createdDate = s.CreatedDate;
            rows.add(row);
            if (rows.size() == ROW_LIMIT) {
                break;
            }
        }
        return rows;
    }
}