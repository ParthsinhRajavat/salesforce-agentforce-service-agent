public with sharing class DeveloperSupportCaseAction {
    public class Request {
        @InvocableVariable(required=true)
        public Id caseId;

        @InvocableVariable
        public String diagnosis;

        @InvocableVariable
        public String rootCauseHypothesis;

        @InvocableVariable
        public String suggestedFix;

        @InvocableVariable
        public Decimal confidence;

        @InvocableVariable
        public String evidenceReferences;

        @InvocableVariable
        public String actionSummary;

        @InvocableVariable
        public String resolutionStatus;

        @InvocableVariable
        public String automationEligibility;
    }

    public class Response {
        @InvocableVariable
        public Id caseId;

        @InvocableVariable
        public String resolutionStatus;

        @InvocableVariable
        public String automationEligibility;

        @InvocableVariable
        public String nextStep;
    }

    @InvocableMethod(
        label='Record Developer Support Diagnosis'
        description='Records an Agentforce diagnosis, evidence, suggested fix, and safe developer handoff on a Case.'
    )
    public static List<Response> recordDiagnosis(List<Request> requests) {
        Map<Id, Request> requestsByCaseId = new Map<Id, Request>();
        for (Request request : requests) {
            if (request != null && request.caseId != null) {
                requestsByCaseId.put(request.caseId, request);
            }
        }

        if (requestsByCaseId.isEmpty()) {
            return new List<Response>();
        }

        String caseQuery = 'SELECT Id';
        if (Schema.sObjectType.Case.fields.Severity__c.isAccessible()) {
            caseQuery += ', Severity__c';
        }
        List<String> caseIdValues = new List<String>();
        for (Id caseId : requestsByCaseId.keySet()) {
            caseIdValues.add('\'' + String.escapeSingleQuotes(String.valueOf(caseId)) + '\'');
        }
        caseQuery += ' FROM Case WHERE Id IN (' + String.join(caseIdValues, ',') + ') FOR UPDATE';
        List<Case> cases = Database.query(caseQuery);

        List<Response> responses = new List<Response>();
        for (Case supportCase : cases) {
            Request request = requestsByCaseId.get(supportCase.Id);
            String severity = Schema.sObjectType.Case.fields.Severity__c.isAccessible()
                ? (String) supportCase.get('Severity__c')
                : null;
            Boolean critical = severity == 'S1 Critical';
            Decimal rawConf = request.confidence;
            Decimal confidencePct = null;
            Decimal confidenceFieldVal = null;
            if (rawConf != null) {
                if (rawConf <= 1.0) {
                    confidencePct = rawConf * 100;
                    confidenceFieldVal = rawConf;
                } else {
                    confidencePct = rawConf;
                    confidenceFieldVal = rawConf / 100.0;
                }
            }

            Boolean lowConfidence = confidencePct == null || confidencePct < 75;
            Boolean requiresDeveloper = critical || lowConfidence || request.automationEligibility == 'Human required';

            String nextEligibility = requiresDeveloper ? 'Human required' : request.automationEligibility;
            String nextStatus = requiresDeveloper ? 'Developer Review' : request.resolutionStatus;
            putIfUpdateable(supportCase, 'Agent_Diagnosis__c', request.diagnosis);
            putIfUpdateable(supportCase, 'Root_Cause_Hypothesis__c', request.rootCauseHypothesis);
            putIfUpdateable(supportCase, 'Suggested_Fix__c', request.suggestedFix);
            putIfUpdateable(supportCase, 'Agent_Confidence__c', confidenceFieldVal);
            putIfUpdateable(supportCase, 'Evidence_References__c', request.evidenceReferences);
            putIfUpdateable(supportCase, 'Agent_Action_Summary__c', request.actionSummary);
            putIfUpdateable(supportCase, 'Automation_Eligibility__c', nextEligibility);
            putIfUpdateable(supportCase, 'Resolution_Status__c', nextStatus);

            Response response = new Response();
            response.caseId = supportCase.Id;
            response.resolutionStatus = nextStatus;
            response.automationEligibility = nextEligibility;
            response.nextStep = requiresDeveloper
                ? 'Developer review required before any remediation.'
                : 'Continue with the approved resolution workflow.';
            responses.add(response);
        }

        update cases;
        return responses;
    }

    private static void putIfUpdateable(SObject record, String fieldName, Object value) {
        Schema.DescribeFieldResult fieldDescribe = Schema.sObjectType.Case.fields.getMap().get(fieldName).getDescribe();
        if (fieldDescribe.isUpdateable()) {
            record.put(fieldName, value);
        }
    }
}