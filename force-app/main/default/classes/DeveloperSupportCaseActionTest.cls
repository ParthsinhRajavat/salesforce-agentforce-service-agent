@IsTest
private class DeveloperSupportCaseActionTest {
    @IsTest
    static void lowConfidenceDiagnosisRequiresDeveloperReview() {
        Case supportCase = new Case(Subject='Login failure', Origin='Web', Status='New');
        insert supportCase;

        DeveloperSupportCaseAction.Request request = new DeveloperSupportCaseAction.Request();
        request.caseId = supportCase.Id;
        request.diagnosis = 'The authentication request is rejected.';
        request.rootCauseHypothesis = 'The token may be expired.';
        request.suggestedFix = 'Validate token expiry and retry authentication.';
        request.confidence = 60;
        request.evidenceReferences = 'Approved authentication runbook';
        request.actionSummary = 'Diagnosis recorded from known-issue search.';
        request.resolutionStatus = 'Agent Resolved';
        request.automationEligibility = 'Safe to automate';

        Test.startTest();
        List<DeveloperSupportCaseAction.Response> responses = DeveloperSupportCaseAction.recordDiagnosis(
            new List<DeveloperSupportCaseAction.Request>{ request }
        );
        Test.stopTest();

        System.assertEquals(1, responses.size());
        System.assertEquals('Developer Review', responses[0].resolutionStatus);
        System.assertEquals('Human required', responses[0].automationEligibility);
    }

    @IsTest
    static void highConfidenceNonCriticalDiagnosisCanContinue() {
        Case supportCase = new Case(Subject='Known UI issue', Origin='Web', Status='New');
        insert supportCase;

        DeveloperSupportCaseAction.Request request = new DeveloperSupportCaseAction.Request();
        request.caseId = supportCase.Id;
        request.diagnosis = 'A known UI configuration issue.';
        request.confidence = 92;
        request.evidenceReferences = 'Known issue KI-001';
        request.actionSummary = 'Matched the known issue.';
        request.resolutionStatus = 'Agent Resolved';
        request.automationEligibility = 'Safe to automate';

        List<DeveloperSupportCaseAction.Response> responses = DeveloperSupportCaseAction.recordDiagnosis(
            new List<DeveloperSupportCaseAction.Request>{ request }
        );

        System.assertEquals('Agent Resolved', responses[0].resolutionStatus);
        System.assertEquals('Safe to automate', responses[0].automationEligibility);
    }
}