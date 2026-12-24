@isTest
public class ProblemRootCauseAnalyzerTest {
    @isTest
    static void writesDraftSummariesAndKeepsProblemNew() {
        ProblemRootCauseAnalyzer.testGateway = new SuccessMock();
        Problem problem = createProblemWithCases();

        Test.startTest();
        new ProblemRootCauseAnalyzer(new Set<Id>{ problem.Id }).execute(null);
        Test.stopTest();

        Problem result = [
            SELECT RootCauseSummary, ResolutionSummary, Status
            FROM Problem
            WHERE Id = :problem.Id
        ];
        System.assertEquals('Likely authentication state mismatch.', result.RootCauseSummary);
        System.assertEquals('Review session handling and retest login flows.', result.ResolutionSummary);
        System.assertEquals('New', result.Status);
    }

    @isTest
    static void preservesProblemWhenModelCallFails() {
        ProblemRootCauseAnalyzer.testGateway = new FailureMock();
        Problem problem = createProblemWithCases();

        Test.startTest();
        new ProblemRootCauseAnalyzer(new Set<Id>{ problem.Id }).execute(null);
        Test.stopTest();

        Problem result = [
            SELECT RootCauseSummary, ResolutionSummary, Status
            FROM Problem
            WHERE Id = :problem.Id
        ];
        System.assertEquals(null, result.RootCauseSummary);
        System.assertEquals(null, result.ResolutionSummary);
        System.assertEquals('New', result.Status);
    }

    @isTest
    static void logsUnavailablePromptTemplateFailure() {
        ProblemRootCauseAnalyzer.testGateway = null;
        Problem problem = createProblemWithCases();

        Test.startTest();
        new ProblemRootCauseAnalyzer(new Set<Id>{ problem.Id }).execute(null);
        Test.stopTest();

        Problem result = [SELECT Status FROM Problem WHERE Id = :problem.Id];
        System.assertEquals('New', result.Status);
        List<ProblemAnalyzerLog__c> logs = [
            SELECT Error_Message__c, Stack_Trace__c
            FROM ProblemAnalyzerLog__c
            WHERE Problem__c = :problem.Id
        ];
        System.assertEquals(1, logs.size());
        System.assert(String.isNotBlank(logs[0].Error_Message__c));
        System.assert(String.isNotBlank(logs[0].Stack_Trace__c));
    }

    @isTest
    static void logsDmlFailureWhenSummaryTooLongToSave() {
        ProblemRootCauseAnalyzer.testGateway = new OversizedMock();
        Problem problem = createProblemWithCases();

        Test.startTest();
        new ProblemRootCauseAnalyzer(new Set<Id>{ problem.Id }).execute(null);
        Test.stopTest();

        Problem result = [SELECT RootCauseSummary, Status FROM Problem WHERE Id = :problem.Id];
        System.assertEquals(null, result.RootCauseSummary, 'The oversized update should have been rejected');
        System.assertEquals('New', result.Status);

        List<ProblemAnalyzerLog__c> logs = [
            SELECT Error_Message__c
            FROM ProblemAnalyzerLog__c
            WHERE Problem__c = :problem.Id
        ];
        System.assertEquals(1, logs.size(), 'The DML failure should be logged, not swallowed');
        System.assert(String.isNotBlank(logs[0].Error_Message__c));
    }

    @isTest
    static void skipsDraftWhenProblemHasNoLinkedCases() {
        ProblemRootCauseAnalyzer.testGateway = new SuccessMock();
        Problem problem = new Problem(
            Subject = 'Orphan problem',
            Description = 'No cases linked.',
            Feature__c = 'Account & Password',
            Error_Type__c = 'Access/Login Issue',
            Case_Count__c = 0,
            Status = 'New',
            Priority = 'Low',
            Auto_Detected__c = true
        );
        insert problem;

        Test.startTest();
        new ProblemRootCauseAnalyzer(new Set<Id>{ problem.Id }).execute(null);
        Test.stopTest();

        Problem result = [SELECT RootCauseSummary, ResolutionSummary FROM Problem WHERE Id = :problem.Id];
        System.assertEquals(null, result.RootCauseSummary);
        System.assertEquals(null, result.ResolutionSummary);
        System.assertEquals(
            0,
            [SELECT COUNT() FROM ProblemAnalyzerLog__c WHERE Problem__c = :problem.Id],
            'A Problem with no linked cases is not a failure and should not be logged'
        );
    }

    @isTest
    static void executeReturnsEarlyWhenNoProblemIds() {
        Test.startTest();
        new ProblemRootCauseAnalyzer(new Set<Id>()).execute(null);
        new ProblemRootCauseAnalyzer(null).execute(null);
        Test.stopTest();

        System.assertEquals(0, [SELECT COUNT() FROM ProblemAnalyzerLog__c]);
    }

    @isTest
    static void enqueueDoesNothingForNullOrEmptyProblemIds() {
        Test.startTest();
        ProblemRootCauseAnalyzer.enqueue(null);
        ProblemRootCauseAnalyzer.enqueue(new Set<Id>());
        System.assertEquals(0, Limits.getAsyncCalls(), 'No queueable job should be enqueued for null/empty problem ids');
        Test.stopTest();
    }

    @isTest
    static void parseDraftParsesRootCauseAndResolutionFromJson() {
        ProblemRootCauseAnalyzer.Draft draft = ProblemRootCauseAnalyzer.parseDraft(
            '{"rootCause":"Root cause text","resolution":"Resolution text"}'
        );
        System.assertEquals('Root cause text', draft.rootCause);
        System.assertEquals('Resolution text', draft.resolution);
    }

    @isTest
    static void parseDraftReturnsNullFieldsWhenJsonIsMissingKeys() {
        ProblemRootCauseAnalyzer.Draft draft = ProblemRootCauseAnalyzer.parseDraft('{}');
        System.assertEquals(null, draft.rootCause);
        System.assertEquals(null, draft.resolution);
    }

    @isTest
    static void parseDraftThrowsOnMalformedJson() {
        try {
            ProblemRootCauseAnalyzer.parseDraft('not valid json');
            System.assert(false, 'Expected a JSONException for malformed input');
        } catch (JSONException ex) {
            System.assert(String.isNotBlank(ex.getMessage()));
        }
    }

    private static Problem createProblemWithCases() {
        List<Case> cases = new List<Case>{
            new Case(Subject = 'Login fails', Description = 'The login button returns an error.',
                Feature__c = 'Account & Password', Error_Type__c = 'Access/Login Issue', Priority = 'Medium'),
            new Case(Subject = 'Cannot sign in', Description = 'Sign-in loops back to the login page.',
                Feature__c = 'Account & Password', Error_Type__c = 'Access/Login Issue', Priority = 'Medium'),
            new Case(Subject = 'Login button broken', Description = 'Clicking login does nothing.',
                Feature__c = 'Account & Password', Error_Type__c = 'Access/Login Issue', Priority = 'High')
        };
        insert cases;

        Problem problem = new Problem(
            Subject = 'Account & Password - Access/Login Issue',
            Description = 'Repeated login failures.',
            Feature__c = 'Account & Password',
            Error_Type__c = 'Access/Login Issue',
            Case_Count__c = 3,
            Status = 'New',
            Priority = 'High',
            Auto_Detected__c = true
        );
        insert problem;

        List<CaseRelatedIssue> links = new List<CaseRelatedIssue>();
        for (Case relatedCase : cases) {
            links.add(new CaseRelatedIssue(
                CaseId = relatedCase.Id,
                RelatedIssueId = problem.Id,
                RelationshipType = 'Root Cause'
            ));
        }
        insert links;
        return problem;
    }

    public class SuccessMock implements ProblemRootCauseAnalyzer.ModelGateway {
        public ProblemRootCauseAnalyzer.Draft generate(List<Case> cases) {
            ProblemRootCauseAnalyzer.Draft draft = new ProblemRootCauseAnalyzer.Draft();
            draft.rootCause = 'Likely authentication state mismatch.';
            draft.resolution = 'Review session handling and retest login flows.';
            return draft;
        }
    }

    private class FailureMock implements ProblemRootCauseAnalyzer.ModelGateway {
        public ProblemRootCauseAnalyzer.Draft generate(List<Case> cases) {
            throw new CalloutException('simulated ConnectApi failure');
        }
    }

    private class OversizedMock implements ProblemRootCauseAnalyzer.ModelGateway {
        public ProblemRootCauseAnalyzer.Draft generate(List<Case> cases) {
            ProblemRootCauseAnalyzer.Draft draft = new ProblemRootCauseAnalyzer.Draft();
            draft.rootCause = 'x'.repeat(32001);
            draft.resolution = 'Valid resolution text.';
            return draft;
        }
    }
}