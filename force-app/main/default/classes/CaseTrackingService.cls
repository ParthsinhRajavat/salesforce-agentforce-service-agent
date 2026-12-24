/**
 * Surfaces case update history (public comments) for customer self-service case tracking,
 * scoped strictly to Cases owned by the already-verified Contact making the request so a
 * case number alone can never be used to read another customer's comments.
 */
public with sharing class CaseTrackingService {
    private static final Integer MAX_COMMENTS = 10;

    @InvocableMethod(
        label='Get Case Updates'
        description='Returns the public comment history for a Case after verifying it belongs to the given verified Contact. Use when the customer asks for updates or history on a case, not just its current status.'
        category='Case Management'
    )
    public static List<CaseUpdatesResult> getCaseUpdates(List<CaseUpdatesRequest> requests) {
        List<CaseUpdatesResult> results = new List<CaseUpdatesResult>();
        if (requests == null || requests.isEmpty()) {
            return results;
        }

        Set<String> caseNumbers = new Set<String>();
        Set<Id> verifiedContactIds = new Set<Id>();
        for (CaseUpdatesRequest req : requests) {
            if (String.isNotBlank(req.caseNumber)) {
                caseNumbers.add(req.caseNumber);
            }
            if (req.verifiedContactId != null) {
                verifiedContactIds.add(req.verifiedContactId);
            }
        }

        Map<String, Case> ownedCasesByKey = new Map<String, Case>();
        if (!caseNumbers.isEmpty() && !verifiedContactIds.isEmpty()) {
            for (Case c : [
                SELECT Id, CaseNumber, ContactId
                FROM Case
                WHERE CaseNumber IN :caseNumbers AND ContactId IN :verifiedContactIds
            ]) {
                ownedCasesByKey.put(requestKey(c.CaseNumber, c.ContactId), c);
            }
        }

        Set<Id> ownedCaseIds = new Set<Id>();
        for (Case c : ownedCasesByKey.values()) {
            ownedCaseIds.add(c.Id);
        }

        Map<Id, List<CaseComment>> commentsByCaseId = new Map<Id, List<CaseComment>>();
        if (!ownedCaseIds.isEmpty()) {
            for (CaseComment cc : [
                SELECT ParentId, CommentBody, CreatedDate
                FROM CaseComment
                WHERE ParentId IN :ownedCaseIds AND IsPublished = true
                ORDER BY CreatedDate DESC
            ]) {
                if (!commentsByCaseId.containsKey(cc.ParentId)) {
                    commentsByCaseId.put(cc.ParentId, new List<CaseComment>());
                }
                if (commentsByCaseId.get(cc.ParentId).size() < MAX_COMMENTS) {
                    commentsByCaseId.get(cc.ParentId).add(cc);
                }
            }
        }

        for (CaseUpdatesRequest req : requests) {
            CaseUpdatesResult result = new CaseUpdatesResult();
            List<String> formattedUpdates = new List<String>();
            Case ownedCase = ownedCasesByKey.get(requestKey(req.caseNumber, req.verifiedContactId));
            if (ownedCase == null) {
                result.found = false;
            } else {
                result.found = true;
                List<CaseComment> comments = commentsByCaseId.get(ownedCase.Id);
                if (comments != null) {
                    for (CaseComment cc : comments) {
                        formattedUpdates.add(cc.CreatedDate.format('yyyy-MM-dd') + ': ' + cc.CommentBody);
                    }
                }
            }
            result.updatesSummary = formattedUpdates.isEmpty() ? '' : String.join(formattedUpdates, '\n');
            results.add(result);
        }

        return results;
    }

    private static String requestKey(String caseNumber, Id contactId) {
        return caseNumber + '||' + contactId;
    }

    public class CaseUpdatesRequest {
        @InvocableVariable(required=true description='The verified Contact Id making the request. Used to confirm the Case belongs to this customer before returning any data.')
        public Id verifiedContactId;
        @InvocableVariable(required=true description='The case number provided by the customer.')
        public String caseNumber;
    }

    public class CaseUpdatesResult {
        @InvocableVariable(description='True when a Case with this number belonging to the verified Contact was found.')
        public Boolean found = false;
        @InvocableVariable(description='Public comments on the case, most recent first, one per line as "date: comment".')
        public String updatesSummary;
    }
}