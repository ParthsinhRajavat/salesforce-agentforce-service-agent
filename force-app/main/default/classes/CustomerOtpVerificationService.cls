/**
 * Generates and verifies one-time email verification codes for Testy's customer
 * authentication topic. Unlike the original template flow, sending a code never
 * requires a matching Contact or User record - the code always goes to whatever
 * email address the customer provides, so first-time/unregistered customers can
 * still verify. When a request does match an existing Contact or User, that Id
 * is still returned so the rest of the conversation can personalize as before.
 *
 * Only one active code exists per email at a time: sending a new code expires
 * any still-active code already issued to that email, and repeat sends within
 * RESEND_COOLDOWN_SECONDS are blocked rather than issuing another code, so a
 * customer always verifies against the single most recently emailed code.
 */
public without sharing class CustomerOtpVerificationService {

    private static final Integer CODE_LENGTH = 6;
    private static final Integer CODE_EXPIRY_MINUTES = 10;
    private static final Integer RESEND_COOLDOWN_SECONDS = 60;
    private static final Integer MAX_VERIFY_ATTEMPTS = 5;
    private static final String GENERIC_SEND_MESSAGE = 'If you have provided a valid email or username, you should receive a verification code to verify your identity. Please enter the code.';
    private static final String GENERIC_SEND_FAILURE_MESSAGE = 'We couldn\'t send the verification code. Please try again.';
    private static final Pattern EMAIL_PATTERN = Pattern.compile('^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$');

    @InvocableMethod(
        label='Send Customer Verification Code'
        description='Generates a one-time code and emails it to the customer. Accepts any valid email address, whether or not it already exists on a Contact or User record, so unregistered customers can still verify their identity. If a matching Contact or User is found, its Id is also returned for downstream personalization. Repeat requests within 60 seconds for the same email are treated as a resend cooldown and do not issue a new code.'
        category='Case Management'
    )
    public static List<SendCodeResult> sendVerificationCode(List<SendCodeRequest> requests) {
        DateTime now = DateTime.now();
        List<String> inputs = new List<String>();
        for (SendCodeRequest req : requests) {
            inputs.add(req.customerToVerify == null ? '' : req.customerToVerify.trim());
        }

        Map<String, Contact> contactByEmail = new Map<String, Contact>();
        for (Contact c : [SELECT Id, Email FROM Contact WHERE Email IN :inputs AND Email != null]) {
            contactByEmail.put(c.Email.toLowerCase(), c);
        }
        Map<String, User> userByEmail = new Map<String, User>();
        Map<String, User> userByUsername = new Map<String, User>();
        for (User u : [SELECT Id, Email, Username FROM User WHERE (Email IN :inputs OR Username IN :inputs) AND IsActive = true]) {
            if (u.Email != null) {
                userByEmail.put(u.Email.toLowerCase(), u);
            }
            if (u.Username != null) {
                userByUsername.put(u.Username.toLowerCase(), u);
            }
        }

        List<SendCodeResult> results = new List<SendCodeResult>();
        String[] targetEmails = new String[requests.size()];
        Set<String> targetEmailSet = new Set<String>();

        for (Integer i = 0; i < requests.size(); i++) {
            String input = inputs[i];
            String key = input.toLowerCase();
            SendCodeResult result = new SendCodeResult();
            result.verificationMessage = GENERIC_SEND_MESSAGE;
            results.add(result);

            Contact matchedContact = contactByEmail.get(key);
            User matchedUser = userByEmail.containsKey(key) ? userByEmail.get(key) : userByUsername.get(key);

            if (matchedContact != null) {
                result.customerId = matchedContact.Id;
                result.customerType = 'Contact';
            } else if (matchedUser != null) {
                result.customerId = matchedUser.Id;
                result.customerType = 'User';
            }

            String targetEmail;
            if (isValidEmail(input)) {
                targetEmail = input;
            } else if (matchedUser != null && matchedUser.Email != null) {
                targetEmail = matchedUser.Email;
            }

            if (String.isNotBlank(targetEmail)) {
                targetEmails[i] = targetEmail;
                targetEmailSet.add(targetEmail.toLowerCase());
            }
        }

        // Only one active (unverified, unexpired) code should exist per email at a
        // time, so the most recent send for an email is looked up here both to
        // enforce the resend cooldown and to invalidate it once a new code issues.
        Map<String, List<Verification_Code__c>> activeCodesByEmail = new Map<String, List<Verification_Code__c>>();
        if (!targetEmailSet.isEmpty()) {
            for (Verification_Code__c vc : [
                SELECT Id, Email__c, CreatedDate, Expires_At__c
                FROM Verification_Code__c
                WHERE Email__c IN :targetEmailSet AND Verified__c = false AND Expires_At__c > :now
                ORDER BY CreatedDate DESC
            ]) {
                String key = vc.Email__c.toLowerCase();
                if (!activeCodesByEmail.containsKey(key)) {
                    activeCodesByEmail.put(key, new List<Verification_Code__c>());
                }
                activeCodesByEmail.get(key).add(vc);
            }
        }

        Id orgWideEmailAddressId;
        List<OrgWideEmailAddress> owAddresses = [SELECT Id FROM OrgWideEmailAddress WHERE IsVerified = true LIMIT 1];
        if (!owAddresses.isEmpty()) {
            orgWideEmailAddressId = owAddresses[0].Id;
        }

        List<PendingSend> pending = new List<PendingSend>();
        List<Messaging.SingleEmailMessage> emails = new List<Messaging.SingleEmailMessage>();

        for (Integer i = 0; i < requests.size(); i++) {
            String targetEmail = targetEmails[i];
            if (String.isBlank(targetEmail)) {
                continue;
            }
            SendCodeResult result = results[i];

            List<Verification_Code__c> existingActive = activeCodesByEmail.get(targetEmail.toLowerCase());
            Verification_Code__c mostRecent = (existingActive != null && !existingActive.isEmpty()) ? existingActive[0] : null;
            if (mostRecent != null && mostRecent.CreatedDate > now.addSeconds(-RESEND_COOLDOWN_SECONDS)) {
                Integer secondsRemaining = RESEND_COOLDOWN_SECONDS - Integer.valueOf((now.getTime() - mostRecent.CreatedDate.getTime()) / 1000);
                result.verificationMessage = 'A code was already sent to your email. Please wait ' + secondsRemaining + ' seconds before requesting another one.';
                continue;
            }

            String code = generateCode();
            String authKey = EncodingUtil.convertToHex(Crypto.generateAesKey(256));
            PendingSend ps = new PendingSend();
            ps.resultIndex = i;
            ps.existingActive = existingActive;
            ps.authenticationKey = authKey;
            ps.verificationCode = new Verification_Code__c(
                Email__c = targetEmail,
                Authentication_Key__c = authKey,
                Code_Hash__c = hashCode(code, authKey),
                Expires_At__c = now.addMinutes(CODE_EXPIRY_MINUTES),
                Attempts__c = 0,
                Verified__c = false
            );
            pending.add(ps);

            Messaging.SingleEmailMessage mail = new Messaging.SingleEmailMessage();
            mail.setToAddresses(new String[]{ targetEmail });
            mail.setSubject('Your verification code');
            mail.setPlainTextBody('Your verification code is: ' + code + '\n\nThis code expires in ' + CODE_EXPIRY_MINUTES + ' minutes. If you did not request this code, you can safely ignore this email.');
            mail.setSaveAsActivity(false);
            if (orgWideEmailAddressId != null) {
                mail.setOrgWideEmailAddressId(orgWideEmailAddressId);
            }
            emails.add(mail);
        }

        List<Verification_Code__c> codesToInsert = new List<Verification_Code__c>();
        List<Verification_Code__c> codesToInvalidate = new List<Verification_Code__c>();
        List<ProblemAnalyzerLog__c> logs = new List<ProblemAnalyzerLog__c>();

        // The customer is only told a code was sent, and the code row only becomes
        // active/verifiable, once Messaging.sendEmail actually confirms the send -
        // never optimistically beforehand. A failed send must not block the resend
        // cooldown either, so the code row is only inserted on confirmed success.
        if (!emails.isEmpty()) {
            try {
                Messaging.SendEmailResult[] sendResults = Messaging.sendEmail(emails, false);
                for (Integer j = 0; j < sendResults.size(); j++) {
                    PendingSend ps = pending[j];
                    SendCodeResult result = results[ps.resultIndex];
                    if (sendResults[j].isSuccess()) {
                        result.authenticationKey = ps.authenticationKey;
                        result.codeSent = true;
                        result.verificationMessage = 'A verification code has been sent to your email. It expires in ' + CODE_EXPIRY_MINUTES + ' minutes.';
                        codesToInsert.add(ps.verificationCode);
                        if (ps.existingActive != null) {
                            for (Verification_Code__c old : ps.existingActive) {
                                old.Expires_At__c = now.addSeconds(-1);
                                codesToInvalidate.add(old);
                            }
                        }
                    } else {
                        String errors = '';
                        for (Messaging.SendEmailError err : sendResults[j].getErrors()) {
                            errors += err.getStatusCode() + ': ' + err.getMessage() + '\n';
                        }
                        result.verificationMessage = GENERIC_SEND_FAILURE_MESSAGE;
                        logs.add(new ProblemAnalyzerLog__c(
                            Error_Message__c = 'OTP email send failed for ' + ps.verificationCode.Email__c + ':\n' + errors
                        ));
                    }
                }
            } catch (Exception e) {
                for (PendingSend ps : pending) {
                    results[ps.resultIndex].verificationMessage = GENERIC_SEND_FAILURE_MESSAGE;
                }
                logs.add(new ProblemAnalyzerLog__c(
                    Error_Message__c = 'OTP email send exception: ' + e.getMessage(),
                    Stack_Trace__c = e.getStackTraceString()
                ));
            }
        }

        if (!codesToInvalidate.isEmpty()) {
            Database.update(codesToInvalidate, false);
        }
        if (!codesToInsert.isEmpty()) {
            insert codesToInsert;
        }
        if (!logs.isEmpty()) {
            insert logs;
        }

        return results;
    }

    static String generateCode() {
        Integer code = Math.mod(Math.abs(Crypto.getRandomInteger()), 1000000);
        return String.valueOf(code).leftPad(CODE_LENGTH, '0');
    }

    public static String hashCode(String code, String salt) {
        Blob digest = Crypto.generateDigest('SHA-256', Blob.valueOf(code + ':' + salt));
        return EncodingUtil.convertToHex(digest);
    }

    private static Boolean isValidEmail(String value) {
        return String.isNotBlank(value) && EMAIL_PATTERN.matcher(value).matches();
    }

    private class PendingSend {
        Integer resultIndex;
        String authenticationKey;
        Verification_Code__c verificationCode;
        List<Verification_Code__c> existingActive;
    }

    public class SendCodeRequest {
        @InvocableVariable(required=true description='The email address or username the customer entered to begin verification.')
        public String customerToVerify;
    }

    public class SendCodeResult {
        @AuraEnabled
        @InvocableVariable(description='A generic message to display to the customer, regardless of whether a code was actually sent.')
        public String verificationMessage;
        @AuraEnabled
        @InvocableVariable(description='Correlates this send with the later verify step. Not shown to the customer.')
        public String authenticationKey;
        @AuraEnabled
        @InvocableVariable(description='True only when a new code was actually emailed this call. False when the request was blocked by the resend cooldown or the input did not resolve to a sendable email.')
        public Boolean codeSent = false;
        @AuraEnabled
        @InvocableVariable(description='The matched Contact or User Id, blank if the email/username does not match an existing record.')
        public String customerId;
        @AuraEnabled
        @InvocableVariable(description='Either Contact or User, blank if no match was found.')
        public String customerType;
    }

}