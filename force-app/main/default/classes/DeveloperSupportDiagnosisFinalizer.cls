/**
 * Stage 3 of the automated developer-support diagnosis pipeline (see
 * DeveloperSupportAutoDiagnosisQueueable for why this is a separate,
 * chained job rather than one step): starts a clean transaction with no
 * prior DML, so it's free to call the Models API via
 * DeveloperSupportAiDiagnosis, then writes the result through
 * DeveloperSupportCaseAction.recordDiagnosis - the same write path
 * Testy_Developer_Support's manual "diagnose this case" flow uses, reused
 * here rather than duplicated.
 * Runs without sharing for the same reason as Stage 1.
 */
public without sharing class DeveloperSupportDiagnosisFinalizer implements Queueable, Database.AllowsCallouts {
    private static final Integer MAX_COMPONENTS_ON_CASE = 3;
    private static final String EVIDENCE_FILE_TITLE = 'Testy technical evidence';
    private final Map<Id, String> codeMatchByCaseId;
    private final Map<Id, String> logContextByCaseId;

    public DeveloperSupportDiagnosisFinalizer(Map<Id, String> codeMatchByCaseId, Map<Id, String> logContextByCaseId) {
        this.codeMatchByCaseId = codeMatchByCaseId;
        this.logContextByCaseId = logContextByCaseId == null ? new Map<Id, String>() : logContextByCaseId;
    }

    public void execute(QueueableContext context) {
        List<Id> caseIds = new List<Id>(codeMatchByCaseId.keySet());
        if (caseIds.isEmpty()) {
            return;
        }

        Map<Id, String> caseContextById = buildCaseContexts(caseIds);

        List<DeveloperSupportAiDiagnosis.Request> diagnosisRequests = new List<DeveloperSupportAiDiagnosis.Request>();
        for (Id caseId : caseIds) {
            DeveloperSupportAiDiagnosis.Request diagnosisRequest = new DeveloperSupportAiDiagnosis.Request();
            diagnosisRequest.caseId = caseId;
            diagnosisRequest.caseContext = caseContextById.get(caseId);
            diagnosisRequest.codeMatchContext = codeMatchByCaseId.get(caseId);
            diagnosisRequest.logContext = logContextByCaseId.get(caseId);
            diagnosisRequests.add(diagnosisRequest);
        }
        List<DeveloperSupportAiDiagnosis.Response> diagnosisResponses = DeveloperSupportAiDiagnosis.diagnose(diagnosisRequests);

        List<DeveloperSupportCaseAction.Request> recordRequests = new List<DeveloperSupportCaseAction.Request>();
        for (Integer i = 0; i < caseIds.size(); i++) {
            DeveloperSupportAiDiagnosis.Response diagnosisResponse = diagnosisResponses.size() > i ? diagnosisResponses[i] : null;
            recordRequests.add(buildRecordRequest(
                caseIds[i],
                caseContextById.get(caseIds[i]),
                codeMatchByCaseId.get(caseIds[i]),
                diagnosisResponse
            ));
        }
        DeveloperSupportCaseAction.recordDiagnosis(recordRequests);
        populateMissingIntakeFields(caseIds, codeMatchByCaseId);
        createEvidenceFiles(codeMatchByCaseId);
    }

    private static void populateMissingIntakeFields(List<Id> caseIds, Map<Id, String> codeMatchByCaseId) {
        List<Case> casesToUpdate = new List<Case>();
        for (Case supportCase : [
            SELECT Id, Subject, Description, Component__c, Issue_Category__c, Actual_Behavior__c, Evidence_References__c
            FROM Case
            WHERE Id IN :caseIds
        ]) {
            String issueText = (safeStr(supportCase.Subject) + ' ' + safeStr(supportCase.Description)).toLowerCase();
            Boolean changed = false;

            if (String.isBlank(supportCase.Component__c)) {
                // Name the Apex/Trigger/Flow/LWC to investigate: the components the AI diagnosis
                // cited as evidence, or failing that the top code-search matches.
                List<DeveloperSupportCaseViewController.AffectedComponent> affected =
                    DeveloperSupportCaseViewController.parseComponents(supportCase.Evidence_References__c, 'AI diagnosis evidence');
                if (affected.isEmpty()) {
                    affected = DeveloperSupportCaseViewController.parseComponents(codeMatchByCaseId.get(supportCase.Id), 'Code search match');
                    while (affected.size() > MAX_COMPONENTS_ON_CASE) {
                        affected.remove(affected.size() - 1);
                    }
                }
                if (!affected.isEmpty()) {
                    supportCase.Component__c = DeveloperSupportCaseViewController.summarize(affected);
                    changed = true;
                } else if (issueText.contains('create post')) {
                    supportCase.Component__c = 'Create Post';
                    changed = true;
                }
            }
            if (String.isBlank(supportCase.Issue_Category__c)
                || supportCase.Issue_Category__c == 'Unknown') {
                if (issueText.contains('upload') || issueText.contains('image') || issueText.contains('file')) {
                    supportCase.Issue_Category__c = 'File Upload';
                    changed = true;
                }
            }
            if (String.isBlank(supportCase.Actual_Behavior__c) && String.isNotBlank(supportCase.Description)) {
                supportCase.Actual_Behavior__c = supportCase.Description;
                changed = true;
            }
            if (changed) {
                casesToUpdate.add(supportCase);
            }
        }
        if (!casesToUpdate.isEmpty()) {
            update casesToUpdate;
        }
    }

    private static DeveloperSupportCaseAction.Request buildRecordRequest(
        Id caseId,
        String caseContext,
        String codeMatchContext,
        DeveloperSupportAiDiagnosis.Response diagnosisResponse
    ) {
        DeveloperSupportCaseAction.Request request = new DeveloperSupportCaseAction.Request();
        request.caseId = caseId;
        request.diagnosis = buildStructuredDiagnosis(caseContext, codeMatchContext, diagnosisResponse);
        request.actionSummary = 'Automated diagnosis run in the background when this Case was created.';
        // The pipeline only diagnoses - it never applies a fix - so the Case goes to a
        // developer for review instead of being marked resolved.
        request.resolutionStatus = 'Developer Review';

        if (diagnosisResponse != null && diagnosisResponse.found) {
            request.rootCauseHypothesis = diagnosisResponse.rootCauseHypothesis;
            request.suggestedFix = diagnosisResponse.suggestedFix;
            request.confidence = diagnosisResponse.confidence;
            request.evidenceReferences = diagnosisResponse.evidenceReferences;
            request.automationEligibility = diagnosisResponse.automationEligibility;
        } else {
            request.confidence = null;
            request.automationEligibility = 'Human required';
        }
        return request;
    }

    private static String buildStructuredDiagnosis(
        String caseContext,
        String codeMatchContext,
        DeveloperSupportAiDiagnosis.Response diagnosisResponse
    ) {
        List<String> sections = new List<String>();
        sections.add('ISSUE\n' + safeStr(caseContext));
        sections.add('RELEVANT TECHNICAL SEARCH\n' + safeStr(codeMatchContext));

        if (diagnosisResponse == null || !diagnosisResponse.found) {
            sections.add('ACTUAL EVIDENCE\nNo model diagnosis was returned. See the attached technical evidence file and ProblemAnalyzerLog records for search errors.');
            sections.add('ROOT CAUSE: Unknown\nInsufficient verified evidence for a root-cause conclusion.');
            sections.add('RECOMMENDED DEVELOPER ACTION\nReview the attached search results, reproduce the issue, and inspect the identified Salesforce components before changing production code.');
            return String.join(sections, '\n\n');
        }

        String rootCauseStatus = String.isBlank(diagnosisResponse.evidenceReferences) ? 'Unknown' : 'Likely';
        sections.add('ACTUAL EVIDENCE\n' + safeStr(diagnosisResponse.evidenceReferences));
        sections.add('ROOT CAUSE: ' + rootCauseStatus + '\n' + safeStr(diagnosisResponse.rootCauseHypothesis));
        sections.add('RECOMMENDED DEVELOPER ACTION\n' + safeStr(diagnosisResponse.suggestedFix));
        return String.join(sections, '\n\n');
    }

    private static Map<Id, String> buildCaseContexts(List<Id> ids) {
        Map<Id, String> chatContextByCaseId = buildChatContexts(ids);
        Map<Id, String> result = new Map<Id, String>();
        for (Case c : [
            SELECT Id, Subject, Description, Component__c, Issue_Category__c,
                   Expected_Behavior__c, Actual_Behavior__c, Reproduction_Steps__c,
                   Conversation_Summary__c, Severity__c, Error_Type__c, Feature__c
            FROM Case WHERE Id IN :ids
        ]) {
            result.put(c.Id,
                'Subject: ' + safeStr(c.Subject) +
                '\nDescription: ' + safeStr(c.Description) +
                '\nComponent: ' + safeStr(c.Component__c) +
                '\nIssue category: ' + safeStr(c.Issue_Category__c) +
                '\nSeverity: ' + safeStr(c.Severity__c) +
                '\nExpected behavior: ' + safeStr(c.Expected_Behavior__c) +
                '\nActual behavior: ' + safeStr(c.Actual_Behavior__c) +
                '\nReproduction steps: ' + safeStr(c.Reproduction_Steps__c) +
                '\nConversation summary: ' + safeStr(c.Conversation_Summary__c) +
                '\nFeature: ' + safeStr(c.Feature__c) +
                '\nError type: ' + safeStr(c.Error_Type__c) +
                safeStr(chatContextByCaseId.get(c.Id))
            );
        }
        return result;
    }

    /**
     * Extra customer-conversation context the Case Description may have
     * dropped: Testy's chat summaries from linked MessagingSessions (written by
     * the Log_Conversation flow) and any comments added to the Case. Raw chat
     * messages are not available - ConversationEntry.Message is empty in this
     * org - so these summaries are the closest thing to the transcript.
     */
    private static Map<Id, String> buildChatContexts(List<Id> ids) {
        Map<Id, List<String>> linesByCaseId = new Map<Id, List<String>>();
        for (MessagingSession chat : [
            SELECT CaseId, Case__c, Summary__c, Feature__c, Error_Type__c
            FROM MessagingSession
            WHERE CaseId IN :ids OR Case__c IN :ids
            ORDER BY CreatedDate ASC
            LIMIT 50
        ]) {
            if (String.isBlank(chat.Summary__c)) {
                continue;
            }
            Id caseId = chat.Case__c != null ? chat.Case__c : chat.CaseId;
            addChatLine(linesByCaseId, caseId, 'Chat summary: ' + chat.Summary__c +
                (String.isBlank(chat.Feature__c) ? '' : ' (feature: ' + chat.Feature__c + ')') +
                (String.isBlank(chat.Error_Type__c) ? '' : ' (error type: ' + chat.Error_Type__c + ')'));
        }
        for (CaseComment comment : [
            SELECT ParentId, CommentBody
            FROM CaseComment
            WHERE ParentId IN :ids
            ORDER BY CreatedDate ASC
            LIMIT 100
        ]) {
            addChatLine(linesByCaseId, comment.ParentId, 'Case comment: ' + comment.CommentBody);
        }

        Map<Id, String> result = new Map<Id, String>();
        for (Id caseId : linesByCaseId.keySet()) {
            result.put(caseId, '\n' + String.join(linesByCaseId.get(caseId), '\n').abbreviate(6000));
        }
        return result;
    }

    private static void addChatLine(Map<Id, List<String>> linesByCaseId, Id caseId, String line) {
        if (!linesByCaseId.containsKey(caseId)) {
            linesByCaseId.put(caseId, new List<String>());
        }
        linesByCaseId.get(caseId).add(line);
    }

    /**
     * Keeps exactly one "Testy technical evidence" file per Case: a re-run adds
     * a new version to the existing file instead of attaching another copy, and
     * any duplicates left by earlier runs are removed (newest one is kept).
     */
    private static void createEvidenceFiles(Map<Id, String> codeMatchByCaseId) {
        Map<Id, Id> existingDocumentByCaseId = new Map<Id, Id>();
        Set<Id> duplicateDocumentIds = new Set<Id>();
        for (ContentDocumentLink link : [
            SELECT LinkedEntityId, ContentDocumentId
            FROM ContentDocumentLink
            WHERE LinkedEntityId IN :codeMatchByCaseId.keySet()
                AND ContentDocument.Title = :EVIDENCE_FILE_TITLE
            ORDER BY ContentDocument.CreatedDate DESC
        ]) {
            if (existingDocumentByCaseId.containsKey(link.LinkedEntityId)) {
                duplicateDocumentIds.add(link.ContentDocumentId);
            } else {
                existingDocumentByCaseId.put(link.LinkedEntityId, link.ContentDocumentId);
            }
        }

        List<ContentVersion> evidenceFiles = new List<ContentVersion>();
        for (Id caseId : codeMatchByCaseId.keySet()) {
            String evidence = codeMatchByCaseId.get(caseId);
            if (String.isBlank(evidence)) {
                continue;
            }
            ContentVersion evidenceFile = new ContentVersion(
                Title = EVIDENCE_FILE_TITLE,
                PathOnClient = 'testy-technical-evidence.txt',
                VersionData = Blob.valueOf(evidence)
            );
            if (existingDocumentByCaseId.containsKey(caseId)) {
                evidenceFile.ContentDocumentId = existingDocumentByCaseId.get(caseId);
                evidenceFile.ReasonForChange = 'Diagnosis re-run';
            } else {
                evidenceFile.FirstPublishLocationId = caseId;
            }
            evidenceFiles.add(evidenceFile);
        }
        if (!evidenceFiles.isEmpty()) {
            Database.insert(evidenceFiles, false);
        }
        if (!duplicateDocumentIds.isEmpty()) {
            List<ContentDocument> duplicates = new List<ContentDocument>();
            for (Id documentId : duplicateDocumentIds) {
                duplicates.add(new ContentDocument(Id = documentId));
            }
            Database.delete(duplicates, false);
        }
    }

    private static String safeStr(String s) {
        return s == null ? '' : s;
    }
}