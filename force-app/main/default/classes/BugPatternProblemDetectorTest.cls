@isTest
private class BugPatternProblemDetectorTest {

    @isTest
    static void createsSingleProblemForThreeMatchingCases() {
        ProblemRootCauseAnalyzer.testGateway = new ProblemRootCauseAnalyzerTest.SuccessMock();
        List<Case> cases = new List<Case>();
        for (Integer i = 0; i < 3; i++) {
            cases.add(new Case(
                Subject = 'Test case ' + i,
                Feature__c = 'Delivery/Shipping',
                Error_Type__c = 'Delayed/Slow',
                Priority = 'Medium'
            ));
        }
        insert cases;

        Test.startTest();
        BugPatternProblemDetector.run();
        Test.stopTest();

        List<Problem> problems = [
            SELECT Id, Case_Count__c, Auto_Detected__c, Status
            FROM Problem
            WHERE Feature__c = 'Delivery/Shipping' AND Error_Type__c = 'Delayed/Slow'
        ];
        System.assertEquals(1, problems.size(), 'Expected exactly one Problem to be created');
        System.assertEquals(3, problems[0].Case_Count__c);
        System.assertEquals(true, problems[0].Auto_Detected__c);
        System.assertEquals('New', problems[0].Status);

        List<CaseRelatedIssue> links = [
            SELECT CaseId FROM CaseRelatedIssue WHERE RelatedIssueId = :problems[0].Id
        ];
        System.assertEquals(3, links.size(), 'Expected all 3 cases linked to the Problem');
    }

    @isTest
    static void doesNotCreateProblemForFewerThanThreeCases() {
        insert new Case(
            Subject = 'Lone case',
            Feature__c = 'Account & Password',
            Error_Type__c = 'Access/Login Issue',
            Priority = 'Low'
        );

        Test.startTest();
        BugPatternProblemDetector.run();
        Test.stopTest();

        List<Problem> problems = [
            SELECT Id FROM Problem
            WHERE Feature__c = 'Account & Password' AND Error_Type__c = 'Access/Login Issue'
        ];
        System.assertEquals(0, problems.size(), 'Should not create a Problem below the threshold');
    }

    @isTest
    static void appendsNewMatchingCaseToExistingOpenProblem() {
        ProblemRootCauseAnalyzer.testGateway = new ProblemRootCauseAnalyzerTest.SuccessMock();
        List<Case> initialCases = new List<Case>();
        for (Integer i = 0; i < 3; i++) {
            initialCases.add(new Case(
                Subject = 'Initial case ' + i,
                Feature__c = 'Order Management',
                Error_Type__c = 'Not Working/Broken',
                Priority = 'High'
            ));
        }
        insert initialCases;

        BugPatternProblemDetector.run();

        Case anotherCase = new Case(
            Subject = 'Later case',
            Feature__c = 'Order Management',
            Error_Type__c = 'Not Working/Broken',
            Priority = 'Critical'
        );
        insert anotherCase;

        Test.startTest();
        BugPatternProblemDetector.run();
        Test.stopTest();

        List<Problem> problems = [
            SELECT Id, Case_Count__c, Priority
            FROM Problem
            WHERE Feature__c = 'Order Management' AND Error_Type__c = 'Not Working/Broken'
        ];
        System.assertEquals(1, problems.size(), 'Should reuse the existing open Problem, not create a second one');
        System.assertEquals(4, problems[0].Case_Count__c);
        System.assertEquals('Critical', problems[0].Priority, 'Priority should escalate when a higher-priority case joins later');
    }

    @isTest
    static void scheduleEveryFourHoursRegistersCronJob() {
        Test.startTest();
        String jobId = BugPatternProblemDetector.scheduleEveryFourHours();
        Test.stopTest();

        CronTrigger job = [SELECT CronExpression, State FROM CronTrigger WHERE Id = :jobId];
        System.assertEquals('0 0 0/4 * * ?', job.CronExpression);
    }
}