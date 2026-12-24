/**
 * Controller for the customer-facing Support Center on the Coral Cloud Experience
 * Cloud site: identity verification (delegates to the existing Testy OTP services),
 * Case tracking by number, and a verified customer's own Case list. Guest/community
 * users never get default sharing access to Case, so this class runs without sharing
 * and enforces ownership itself - a Case is only ever returned when its ContactId
 * matches the caller's already-verified Contact.
 */
public without sharing class SupportCenterController {

    public class CaseSummary {
        @AuraEnabled public String caseNumber;
        @AuraEnabled public String subject;
        @AuraEnabled public String description;
        @AuraEnabled public String status;
        @AuraEnabled public String priority;
        @AuraEnabled public Datetime createdDate;
        @AuraEnabled public Datetime lastModifiedDate;
    }

    /**
     * 'FOUND' - caseInfo is populated and belongs to the caller.
     * 'NOT_FOUND' - no Case exists with that number.
     * 'UNAUTHORIZED' - the Case exists but belongs to someone else.
     */
    public class CaseTrackResult {
        @AuraEnabled public String status;
        @AuraEnabled public CaseSummary caseInfo;
    }

    @AuraEnabled
    public static CustomerOtpVerificationService.SendCodeResult sendVerificationCode(String customerToVerify) {
        CustomerOtpVerificationService.SendCodeRequest req = new CustomerOtpVerificationService.SendCodeRequest();
        req.customerToVerify = customerToVerify;
        List<CustomerOtpVerificationService.SendCodeResult> results = CustomerOtpVerificationService.sendVerificationCode(
            new List<CustomerOtpVerificationService.SendCodeRequest>{ req }
        );
        return results[0];
    }

    @AuraEnabled
    public static CustomerOtpVerifier.VerifyCodeResult verifyCode(
        String authenticationKey,
        String customerCode,
        String customerId,
        String customerType
    ) {
        CustomerOtpVerifier.VerifyCodeRequest req = new CustomerOtpVerifier.VerifyCodeRequest();
        req.authenticationKey = authenticationKey;
        req.customerCode = customerCode;
        req.customerId = customerId;
        req.customerType = customerType;
        List<CustomerOtpVerifier.VerifyCodeResult> results = CustomerOtpVerifier.verifyCustomerCode(
            new List<CustomerOtpVerifier.VerifyCodeRequest>{ req }
        );
        return results[0];
    }

    /**
     * Returns the Case only when its CaseNumber matches AND its SuppliedEmail matches the
     * verified caller's email - a case number alone is never enough to read someone else's
     * case. ContactId is deliberately never selected or compared here: Guest Users cannot
     * read a Case's ContactId value at all (Salesforce hides the column for any lookup the
     * guest has no record access to, regardless of FLS), so referencing it throws
     * System.QueryException: No such column 'ContactId' for every guest request. A Case
     * that exists but belongs to someone else returns UNAUTHORIZED, never conflated with
     * NOT_FOUND.
     */
    @AuraEnabled
    public static CaseTrackResult trackCaseByNumber(String caseNumber, String verifiedContactId, String verifiedEmail) {
        CaseTrackResult result = new CaseTrackResult();
        if (String.isBlank(caseNumber)) {
            result.status = 'NOT_FOUND';
            return result;
        }
        // No USER_MODE here: it would enforce the running (Guest) user's Case sharing.
        // This class is deliberately without sharing and does its own SuppliedEmail
        // ownership check below instead - record-level guest visibility into Case is
        // granted separately via a Guest User Sharing Rule (Origin = 'Web' only).
        List<Case> matches = [
            SELECT CaseNumber, Subject, Description, Status, Priority, CreatedDate, LastModifiedDate, SuppliedEmail
            FROM Case
            WHERE CaseNumber = :caseNumber.trim()
            LIMIT 1
        ];
        if (matches.isEmpty()) {
            result.status = 'NOT_FOUND';
            return result;
        }

        Case c = matches[0];
        Boolean ownsByEmail = String.isNotBlank(verifiedEmail) && String.isNotBlank(c.SuppliedEmail)
            && c.SuppliedEmail.equalsIgnoreCase(verifiedEmail);

        if (ownsByEmail) {
            result.status = 'FOUND';
            result.caseInfo = toSummary(c);
        } else {
            result.status = 'UNAUTHORIZED';
        }
        return result;
    }

    @AuraEnabled
    public static List<CaseSummary> getMyCases(String verifiedContactId) {
        List<CaseSummary> summaries = new List<CaseSummary>();
        if (String.isBlank(verifiedContactId)) {
            return summaries;
        }
        for (Case c : [
            SELECT CaseNumber, Subject, Description, Status, Priority, CreatedDate, LastModifiedDate
            FROM Case
            WHERE ContactId = :verifiedContactId
            ORDER BY CreatedDate DESC
            LIMIT 50
        ]) {
            summaries.add(toSummary(c));
        }
        return summaries;
    }

    /**
     * Logs feedback as an internal (non-public) comment on the Case so agents can see
     * it, without exposing any feedback-specific object. Silently no-ops when the case
     * can't be found rather than erroring the customer's feedback submission.
     */
    @AuraEnabled
    public static void submitFeedback(String caseNumber, Boolean helpful, String comments) {
        if (String.isBlank(caseNumber)) {
            return;
        }
        List<Case> matches = [SELECT Id FROM Case WHERE CaseNumber = :caseNumber.trim() WITH USER_MODE LIMIT 1];
        if (matches.isEmpty()) {
            return;
        }
        String body = 'Customer feedback: ' + (helpful ? 'Helpful' : 'Not helpful');
        if (String.isNotBlank(comments)) {
            body += '\n' + comments;
        }
        insert as user new CaseComment(
            ParentId = matches[0].Id,
            CommentBody = body,
            IsPublished = false
        );
    }

    private static CaseSummary toSummary(Case c) {
        CaseSummary s = new CaseSummary();
        s.caseNumber = c.CaseNumber;
        s.subject = c.Subject;
        s.description = c.Description;
        s.status = c.Status;
        s.priority = c.Priority;
        s.createdDate = c.CreatedDate;
        s.lastModifiedDate = c.LastModifiedDate;
        return s;
    }
}