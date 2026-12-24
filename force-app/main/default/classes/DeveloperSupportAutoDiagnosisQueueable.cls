/**
 * Stage 1 of the automated developer-support diagnosis pipeline: runs
 * DeveloperSupportCodeSearchAction for Cases Testy just created. That action
 * logs its own callout failures via DML, and Salesforce refuses to start a
 * new callout once a transaction has uncommitted DML - so the log-fetch and
 * Models API diagnosis steps CANNOT run in this same transaction. Stage 1
 * hands the code search results to a freshly-enqueued Stage 2
 * (DeveloperSupportLogFetchQueueable), which starts a clean transaction and
 * is then free to call out for Apex debug logs.
 * Runs without sharing because it must be able to diagnose every qualifying
 * Case regardless of the enqueuing context's sharing visibility.
 */
public without sharing class DeveloperSupportAutoDiagnosisQueueable implements Queueable, Database.AllowsCallouts {
    private static final Integer MAX_CASES_PER_JOB = 10;

    private final List<Id> caseIds;

    public DeveloperSupportAutoDiagnosisQueueable(Set<Id> caseIds) {
        this.caseIds = new List<Id>(caseIds);
    }

    public void execute(QueueableContext context) {
        List<Id> idsToProcess = new List<Id>();
        for (Id caseId : caseIds) {
            if (idsToProcess.size() >= MAX_CASES_PER_JOB) {
                break;
            }
            idsToProcess.add(caseId);
        }
        if (idsToProcess.isEmpty()) {
            return;
        }

        List<DeveloperSupportCodeSearchAction.Request> searchRequests = new List<DeveloperSupportCodeSearchAction.Request>();
        for (Id caseId : idsToProcess) {
            DeveloperSupportCodeSearchAction.Request searchRequest = new DeveloperSupportCodeSearchAction.Request();
            searchRequest.caseId = caseId;
            searchRequests.add(searchRequest);
        }
        List<DeveloperSupportCodeSearchAction.Response> searchResponses = DeveloperSupportCodeSearchAction.search(searchRequests);

        Map<Id, String> codeMatchByCaseId = new Map<Id, String>();
        for (Integer i = 0; i < idsToProcess.size(); i++) {
            DeveloperSupportCodeSearchAction.Response searchResponse = searchResponses.size() > i ? searchResponses[i] : null;
            codeMatchByCaseId.put(
                idsToProcess[i],
                searchResponse != null && searchResponse.found
                    ? searchResponse.rankedSnippets
                    : 'No matching org code/config was found by the automated search.'
            );
        }

        System.enqueueJob(new DeveloperSupportLogFetchQueueable(codeMatchByCaseId));
    }
}