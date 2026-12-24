/**
 * Creates a Case and confirms it in the same transaction, returning its real
 * Id, CaseNumber, Status, Priority, and Subject directly from the insert
 * result. Replaces the managed Create Case with Enhanced Data flow for
 * agent-driven case creation: that flow does not reliably set ContactId
 * (confirmed against live data - it was always blank), and its record output
 * can't be read reliably by the agent either, so there was no safe way to
 * confirm creation or link the Case to the verified Contact afterward.
 * Creating and confirming atomically here removes both problems and any race
 * condition from a follow-up query.
 *
 * A Case is never inserted unless authenticationKey matches a
 * Verification_Code__c with Verified__c = true - the agent's own conversation
 * state is not trusted as proof that OTP verification actually happened.
 * ContactId/AccountId are resolved here by looking up Contact.Email against
 * that same verified email, rather than trusting the agent-supplied
 * contactId - the agent's VerifiedCustomerId can hold a User Id instead of a
 * Contact Id when the verified email matches a User record, which would
 * otherwise be assigned into Case.ContactId and fail the insert. Declared
 * without sharing for the same reason as CustomerOtpVerificationService: the
 * Contact match must succeed regardless of the running user's own sharing
 * visibility into that Contact.
 */
public without sharing class CaseCreationService {

    @InvocableMethod(
        label='Create Case And Confirm'
        description='Creates a Case for the customer and immediately confirms it, returning its real Case Id, CaseNumber, and Status from the same transaction. Use this to create a case - never use a separate action to look up the Case Number afterward. Requires the authenticationKey from a completed Send/Verify Customer Verification Code flow - a Case is never created unless that key is verified, regardless of what the customer confirms in conversation.'
        category='Case Management'
    )
    public static List<CreateCaseResult> createAndConfirmCase(List<CreateCaseRequest> requests) {
        Set<String> authKeys = new Set<String>();
        for (CreateCaseRequest req : requests) {
            if (String.isNotBlank(req.authenticationKey)) {
                authKeys.add(req.authenticationKey);
            }
        }
        Set<String> verifiedAuthKeys = new Set<String>();
        Map<String, String> verifiedEmailByAuthKey = new Map<String, String>();
        if (!authKeys.isEmpty()) {
            for (Verification_Code__c vc : [
                SELECT Authentication_Key__c, Email__c FROM Verification_Code__c
                WHERE Authentication_Key__c IN :authKeys AND Verified__c = true
            ]) {
                verifiedAuthKeys.add(vc.Authentication_Key__c);
                verifiedEmailByAuthKey.put(vc.Authentication_Key__c, vc.Email__c);
            }
        }

        // The verified email is the authoritative source for the Contact to link -
        // not the agent-supplied contactId, which can be stale or (per the class
        // header) a User Id. Contact.AccountId comes along for the same lookup.
        Map<String, Contact> contactByEmail = new Map<String, Contact>();
        if (!verifiedEmailByAuthKey.isEmpty()) {
            for (Contact c : [
                SELECT Id, AccountId, Email FROM Contact
                WHERE Email IN :verifiedEmailByAuthKey.values() AND Email != null
            ]) {
                contactByEmail.put(c.Email.toLowerCase(), c);
            }
        }

        List<CreateCaseResult> results = new List<CreateCaseResult>();
        for (Integer i = 0; i < requests.size(); i++) {
            results.add(new CreateCaseResult());
        }

        List<Case> casesToInsert = new List<Case>();
        List<Integer> requestIndexForCase = new List<Integer>();
        for (Integer i = 0; i < requests.size(); i++) {
            CreateCaseRequest req = requests[i];
            if (!verifiedAuthKeys.contains(req.authenticationKey)) {
                results[i].found = false;
                results[i].message = 'Identity verification is required before a case can be created. Please verify your email with a one-time code first.';
                continue;
            }

            String verifiedEmail = verifiedEmailByAuthKey.get(req.authenticationKey);
            Contact matchedContact = String.isNotBlank(verifiedEmail) ? contactByEmail.get(verifiedEmail.toLowerCase()) : null;
            // Only trust the agent-supplied contactId as a fallback, and only when it is
            // actually a Contact Id (prefix 003) - see class header for why VerifiedCustomerId
            // can otherwise hold a User Id that would fail the insert if assigned here.
            Id fallbackContactId = (matchedContact == null && req.contactId != null && String.valueOf(req.contactId).startsWith('003'))
                ? req.contactId
                : null;

            Case newCase = new Case(
                ContactId = matchedContact != null ? matchedContact.Id : fallbackContactId,
                AccountId = matchedContact != null ? matchedContact.AccountId : null,
                Subject = req.subject,
                Description = req.description,
                Origin = 'Web',
                SuppliedEmail = (matchedContact == null && fallbackContactId == null) ? verifiedEmail : null
            );
            if (String.isNotBlank(req.severity)) {
                newCase.Severity__c = req.severity;
            }
            if (String.isNotBlank(req.issueCategory)) {
                newCase.Issue_Category__c = req.issueCategory;
            }
            if (String.isNotBlank(req.component)) {
                newCase.Component__c = req.component;
            }
            if (String.isNotBlank(req.expectedBehavior)) {
                newCase.Expected_Behavior__c = req.expectedBehavior;
            }
            if (String.isNotBlank(req.actualBehavior)) {
                newCase.Actual_Behavior__c = req.actualBehavior;
            }
            casesToInsert.add(newCase);
            requestIndexForCase.add(i);
        }

        Database.SaveResult[] saveResults = Database.insert(casesToInsert, false);

        Set<Id> insertedCaseIds = new Set<Id>();
        for (Integer i = 0; i < saveResults.size(); i++) {
            if (saveResults[i].isSuccess()) {
                insertedCaseIds.add(saveResults[i].getId());
            }
        }
        // Only Id is populated back onto the sObject after insert - CaseNumber and
        // Status are server/database assigned and must be read back with a query.
        Map<Id, Case> insertedCasesById = queryCasesById(insertedCaseIds);

        // A successful insert is the actual source of truth that the Case exists -
        // the read-back query is only there to enrich the response with CaseNumber
        // and Status. If a just-inserted Id doesn't come back on the first read,
        // retry once instead of treating a confirmed insert as if it never happened.
        Set<Id> missingAfterFirstRead = new Set<Id>();
        for (Id insertedId : insertedCaseIds) {
            if (!insertedCasesById.containsKey(insertedId)) {
                missingAfterFirstRead.add(insertedId);
            }
        }
        if (!missingAfterFirstRead.isEmpty()) {
            insertedCasesById.putAll(queryCasesById(missingAfterFirstRead));
        }

        List<ProblemAnalyzerLog__c> logs = new List<ProblemAnalyzerLog__c>();
        List<Messaging.SingleEmailMessage> confirmationEmails = new List<Messaging.SingleEmailMessage>();
        for (Integer j = 0; j < saveResults.size(); j++) {
            Integer reqIndex = requestIndexForCase[j];
            CreateCaseResult result = results[reqIndex];
            Database.SaveResult sr = saveResults[j];
            if (sr.isSuccess()) {
                Case created = insertedCasesById.get(sr.getId());
                result.found = true;
                result.caseId = sr.getId();
                result.caseNumber = created?.CaseNumber;
                result.status = created?.Status;
                result.priority = created?.Priority;
                result.subject = created?.Subject;
                if (created == null) {
                    logs.add(new ProblemAnalyzerLog__c(
                        Error_Message__c = 'Case ' + sr.getId() + ' was inserted successfully but could not be read back to confirm CaseNumber/Status (subject "' + requests[reqIndex].subject + '").'
                    ));
                } else {
                    String recipientEmail = String.isNotBlank(created.Contact?.Email) ? created.Contact.Email : created.SuppliedEmail;
                    if (String.isNotBlank(recipientEmail)) {
                        confirmationEmails.add(buildConfirmationEmail(recipientEmail, created));
                    }
                }
            } else {
                result.found = false;
                List<String> errorMessages = new List<String>();
                for (Database.Error err : sr.getErrors()) {
                    errorMessages.add(err.getStatusCode() + ': ' + err.getMessage());
                }
                logs.add(new ProblemAnalyzerLog__c(
                    Error_Message__c = 'Case creation failed for subject "' + requests[reqIndex].subject + '": ' + String.join(errorMessages, '; ')
                ));
            }
        }

        if (!logs.isEmpty()) {
            Database.insert(logs, false);
        }

        sendConfirmationEmails(confirmationEmails);

        return results;
    }

    private static Messaging.SingleEmailMessage buildConfirmationEmail(String recipientEmail, Case created) {
        Messaging.SingleEmailMessage mail = new Messaging.SingleEmailMessage();
        mail.setToAddresses(new String[]{ recipientEmail });
        mail.setSubject('Your support case ' + created.CaseNumber + ' has been created');
        mail.setPlainTextBody(
            'Hi,\n\n' +
            'Your support case has been created successfully.\n\n' +
            'Case Number: ' + created.CaseNumber + '\n' +
            'Status: ' + created.Status + '\n' +
            'Priority: ' + created.Priority + '\n' +
            'Subject: ' + created.Subject + '\n\n' +
            'We will follow up with you on this case. You can also ask for this case number anytime in your chat with us to check its status.'
        );
        mail.setSaveAsActivity(false);
        return mail;
    }

    // Best-effort: an email delivery problem must never turn a confirmed Case
    // creation into a reported failure - it's only logged, never surfaced as found = false.
    private static void sendConfirmationEmails(List<Messaging.SingleEmailMessage> confirmationEmails) {
        if (confirmationEmails.isEmpty()) {
            return;
        }
        List<OrgWideEmailAddress> owAddresses = [SELECT Id FROM OrgWideEmailAddress WHERE IsVerified = true LIMIT 1];
        if (!owAddresses.isEmpty()) {
            for (Messaging.SingleEmailMessage mail : confirmationEmails) {
                mail.setOrgWideEmailAddressId(owAddresses[0].Id);
            }
        }
        try {
            Messaging.SendEmailResult[] sendResults = Messaging.sendEmail(confirmationEmails, false);
            List<ProblemAnalyzerLog__c> emailLogs = new List<ProblemAnalyzerLog__c>();
            for (Messaging.SendEmailResult sendResult : sendResults) {
                if (!sendResult.isSuccess()) {
                    String errors = '';
                    for (Messaging.SendEmailError err : sendResult.getErrors()) {
                        errors += err.getStatusCode() + ': ' + err.getMessage() + '\n';
                    }
                    emailLogs.add(new ProblemAnalyzerLog__c(
                        Error_Message__c = 'Case confirmation email send failed:\n' + errors
                    ));
                }
            }
            if (!emailLogs.isEmpty()) {
                insert emailLogs;
            }
        } catch (Exception e) {
            insert new ProblemAnalyzerLog__c(
                Error_Message__c = 'Case confirmation email send exception: ' + e.getMessage() + ' (line ' + e.getLineNumber() + ')',
                Stack_Trace__c = e.getStackTraceString()
            );
        }
    }

    private static Map<Id, Case> queryCasesById(Set<Id> caseIds) {
        return caseIds.isEmpty()
            ? new Map<Id, Case>()
            : new Map<Id, Case>([SELECT Id, CaseNumber, Status, Priority, Subject, ContactId, SuppliedEmail, Contact.Email FROM Case WHERE Id IN :caseIds]);
    }

    public class CreateCaseRequest {
        @InvocableVariable(required=true description='The authenticationKey from the Send/Verify Customer Verification Code steps. Must correspond to a code the customer has already successfully verified, or no Case is created.')
        public String authenticationKey;
        @InvocableVariable(description='The verified Contact Id to link this Case to, if known. Only used as a fallback when Contact.Email does not match the verified email.')
        public Id contactId;
        @InvocableVariable(required=true description='A short subject line summarizing the issue.')
        public String subject;
        @InvocableVariable(required=true description='The full case description, including the customer concern and troubleshooting attempted.')
        public String description;
        @InvocableVariable(description='Issue severity: one of S1 Critical, S2 High, S3 Medium, S4 Low. Leave blank if unclear - the field defaults to S3 Medium.')
        public String severity;
        @InvocableVariable(description='Issue category: one of Access, Integration, UI, Data, Performance, Deployment, Unknown. Leave blank if unclear - the field defaults to Unknown.')
        public String issueCategory;
        @InvocableVariable(description='The likely component, feature area, or class name, only when clearly supported by the conversation. Leave blank rather than guessing.')
        public String component;
        @InvocableVariable(description='What the customer expected to happen, in their own terms. Leave blank if not clearly stated.')
        public String expectedBehavior;
        @InvocableVariable(description='What actually happened instead, in their own terms. Leave blank if not clearly stated.')
        public String actualBehavior;
    }

    public class CreateCaseResult {
        @InvocableVariable(description='True if the Case was successfully created and confirmed.')
        public Boolean found = false;
        @InvocableVariable(description='The Id of the created Case. Blank if creation failed.')
        public String caseId;
        @InvocableVariable(description='The real Case Number, e.g. 00001234. Blank if creation failed.')
        public String caseNumber;
        @InvocableVariable(description='The Case Status. Blank if creation failed.')
        public String status;
        @InvocableVariable(description='The Case Priority. Blank if creation failed.')
        public String priority;
        @InvocableVariable(description='The Case Subject as stored on the record. Blank if creation failed.')
        public String subject;
        @InvocableVariable(description='Set only when creation was blocked, e.g. because identity verification has not been completed. Blank on success.')
        public String message;
    }
}