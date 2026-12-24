@IsTest
private class DeveloperSupportCodeSearchActionTest {
    private class ToolingApiMock implements HttpCalloutMock {
        private Boolean forceFailure;
        ToolingApiMock(Boolean forceFailure) {
            this.forceFailure = forceFailure;
        }
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            res.setHeader('Content-Type', 'application/json');
            if (forceFailure) {
                res.setStatusCode(500);
                res.setBody('{"error":"internal error"}');
                return res;
            }
            res.setStatusCode(200);
            if (req.getEndpoint().contains('ApexClass')) {
                res.setBody('{"records":[{"Id":"01p000000000001AAA","Name":"InventorySyncBatchHandler",' +
                    '"Body":"public class InventorySyncBatchHandler { void run() { System.debug(' +
                    '\'InventorySyncBatch running\'); } }"}]}');
            } else {
                res.setBody('{"records":[]}');
            }
            return res;
        }
    }

    @IsTest
    static void searchFindsMatchingApexClass() {
        Case supportCase = new Case(
            Subject = 'Error in InventorySyncBatch processing',
            Description = 'The InventorySyncBatch job is failing intermittently',
            Origin = 'Web',
            Status = 'New'
        );
        insert supportCase;

        DeveloperSupportCodeSearchAction.Request request = new DeveloperSupportCodeSearchAction.Request();
        request.caseId = supportCase.Id;

        Test.setMock(HttpCalloutMock.class, new ToolingApiMock(false));

        Test.startTest();
        List<DeveloperSupportCodeSearchAction.Response> responses = DeveloperSupportCodeSearchAction.search(
            new List<DeveloperSupportCodeSearchAction.Request>{ request }
        );
        Test.stopTest();

        System.assertEquals(1, responses.size());
        System.assertEquals(true, responses[0].found);
        System.assert(responses[0].rankedSnippets.contains('InventorySyncBatchHandler'),
            'Expected the ranked snippets to reference the matching Apex class.');
        System.assert(responses[0].searchKeywords.contains('InventorySyncBatch'),
            'Expected InventorySyncBatch to be extracted as a search keyword.');
    }

    @IsTest
    static void bulkRequestsAreHandledTogether() {
        List<Case> cases = new List<Case>{
            new Case(Subject = 'InventorySyncBatch error one', Origin = 'Web', Status = 'New'),
            new Case(Subject = 'InventorySyncBatch error two', Origin = 'Web', Status = 'New')
        };
        insert cases;

        List<DeveloperSupportCodeSearchAction.Request> requests = new List<DeveloperSupportCodeSearchAction.Request>();
        for (Case c : cases) {
            DeveloperSupportCodeSearchAction.Request request = new DeveloperSupportCodeSearchAction.Request();
            request.caseId = c.Id;
            requests.add(request);
        }

        Test.setMock(HttpCalloutMock.class, new ToolingApiMock(false));

        Test.startTest();
        List<DeveloperSupportCodeSearchAction.Response> responses = DeveloperSupportCodeSearchAction.search(requests);
        Test.stopTest();

        System.assertEquals(2, responses.size());
        for (DeveloperSupportCodeSearchAction.Response response : responses) {
            System.assertEquals(true, response.found);
        }
    }

    @IsTest
    static void missingCaseIdReturnsErrorWithoutCallout() {
        DeveloperSupportCodeSearchAction.Request request = new DeveloperSupportCodeSearchAction.Request();
        request.caseId = null;

        Test.startTest();
        List<DeveloperSupportCodeSearchAction.Response> responses = DeveloperSupportCodeSearchAction.search(
            new List<DeveloperSupportCodeSearchAction.Request>{ request }
        );
        Test.stopTest();

        System.assertEquals(1, responses.size());
        System.assertEquals(false, responses[0].found);
        System.assert(responses[0].errorMessage.contains('No Case Id'),
            'Expected a clear error when no Case Id is provided.');
    }

    @IsTest
    static void caseNotFoundReturnsError() {
        Case supportCase = new Case(Subject = 'Temp', Origin = 'Web', Status = 'New');
        insert supportCase;
        Id deletedCaseId = supportCase.Id;
        delete supportCase;

        DeveloperSupportCodeSearchAction.Request request = new DeveloperSupportCodeSearchAction.Request();
        request.caseId = deletedCaseId;

        Test.startTest();
        List<DeveloperSupportCodeSearchAction.Response> responses = DeveloperSupportCodeSearchAction.search(
            new List<DeveloperSupportCodeSearchAction.Request>{ request }
        );
        Test.stopTest();

        System.assertEquals(false, responses[0].found);
        System.assert(responses[0].errorMessage.contains('not found'),
            'Expected an error when the Case cannot be found.');
    }

    @IsTest
    static void calloutFailureIsLoggedAndReturnsNoMatch() {
        Case supportCase = new Case(
            Subject = 'InventorySyncBatch error',
            Description = 'InventorySyncBatch keeps failing',
            Origin = 'Web',
            Status = 'New'
        );
        insert supportCase;

        DeveloperSupportCodeSearchAction.Request request = new DeveloperSupportCodeSearchAction.Request();
        request.caseId = supportCase.Id;

        Test.setMock(HttpCalloutMock.class, new ToolingApiMock(true));

        Test.startTest();
        List<DeveloperSupportCodeSearchAction.Response> responses = DeveloperSupportCodeSearchAction.search(
            new List<DeveloperSupportCodeSearchAction.Request>{ request }
        );
        Test.stopTest();

        System.assertEquals(false, responses[0].found);
        List<ProblemAnalyzerLog__c> logs = [SELECT Id, Error_Message__c FROM ProblemAnalyzerLog__c];
        System.assert(!logs.isEmpty(), 'Expected a failure log to be written when the Tooling API callout fails.');
    }
}