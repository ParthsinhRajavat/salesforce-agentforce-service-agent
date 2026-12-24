// Read-only data provider for the Testy Ops Console LWC: pipeline counts plus the
// four drill-down lists (Case Management, Automation, Developer Support, AI Support Agent).
// Delegates the actual queries to TestyPipelineMetricsService, shared with the
// Coral Cloud AI Experience Cloud page.
public with sharing class TestyOpsConsoleController {

    public class DashboardData {
        @AuraEnabled public TestyPipelineMetricsService.PipelineStats stats;
        @AuraEnabled public List<TestyPipelineMetricsService.CaseRow> recentCases;
        @AuraEnabled public List<TestyPipelineMetricsService.CaseRow> automationCases;
        @AuraEnabled public List<TestyPipelineMetricsService.CaseRow> developerReviewCases;
        @AuraEnabled public List<TestyPipelineMetricsService.SessionRow> agentSessions;
    }

    @AuraEnabled(cacheable=true)
    public static DashboardData getDashboardData() {
        DashboardData data = new DashboardData();
        data.stats = TestyPipelineMetricsService.getPipelineStats();
        data.recentCases = TestyPipelineMetricsService.getCases(null);
        data.automationCases = TestyPipelineMetricsService.getCases('automation');
        data.developerReviewCases = TestyPipelineMetricsService.getCases('developer');
        data.agentSessions = TestyPipelineMetricsService.getRecentSessions();
        return data;
    }
}