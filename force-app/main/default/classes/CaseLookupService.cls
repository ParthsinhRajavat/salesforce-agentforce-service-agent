/**
 * Confirms a Case actually exists and returns its real CaseNumber/Status as plain
 * text. Looks the Case up by the verified Contact rather than by an Id extracted
 * from Create Case with Enhanced Data's output, because that action's generic
 * record output isn't reliably readable by the agent - querying fresh by contact
 * here guarantees the Case Number told to the customer is real, never guessed.
 */
public with sharing class CaseLookupService {

    private static final Integer RECENT_CASE_WINDOW_MINUTES = 30;

    @InvocableMethod(
        label='Get Latest Case For Contact'
        description='Given a verified Contact Id, retrieves the most recently created Case (Id, CaseNumber, Status) for that Contact directly from the database. Call this immediately after creating a Case to confirm it was really created and get its real Case Number before telling the customer anything about it.'
        category='Case Management'
    )
    public static List<LatestCaseResult> getLatestCaseForContact(List<ContactIdRequest> requests) {
        Set<Id> contactIds = new Set<Id>();
        for (ContactIdRequest req : requests) {
            if (req.contactId != null) {
                contactIds.add(req.contactId);
            }
        }

        Datetime recentCutoff = Datetime.now().addMinutes(-RECENT_CASE_WINDOW_MINUTES);
        Map<Id, Case> latestCaseByContact = new Map<Id, Case>();
        if (!contactIds.isEmpty()) {
            for (Case c : [
                SELECT Id, CaseNumber, Status, ContactId
                FROM Case
                WHERE ContactId IN :contactIds AND CreatedDate >= :recentCutoff
                ORDER BY CreatedDate DESC
            ]) {
                if (!latestCaseByContact.containsKey(c.ContactId)) {
                    latestCaseByContact.put(c.ContactId, c);
                }
            }
        }

        List<LatestCaseResult> results = new List<LatestCaseResult>();
        for (ContactIdRequest req : requests) {
            LatestCaseResult result = new LatestCaseResult();
            Case c = req.contactId != null ? latestCaseByContact.get(req.contactId) : null;
            result.found = c != null;
            result.caseId = c != null ? c.Id : null;
            result.caseNumber = c != null ? c.CaseNumber : null;
            result.status = c != null ? c.Status : null;
            results.add(result);
        }
        return results;
    }

    public class ContactIdRequest {
        @InvocableVariable(required=true description='The verified Contact Id whose most recently created Case should be retrieved.')
        public Id contactId;
    }

    public class LatestCaseResult {
        @InvocableVariable(description='True if a recently created Case for this Contact was found.')
        public Boolean found = false;
        @InvocableVariable(description='The Id of the found Case. Blank if not found.')
        public String caseId;
        @InvocableVariable(description='The real Case Number, e.g. 00001234. Blank if not found.')
        public String caseNumber;
        @InvocableVariable(description='The Case Status. Blank if not found.')
        public String status;
    }
}