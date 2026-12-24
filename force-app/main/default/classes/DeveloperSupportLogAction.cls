/**
 * Fetches recent Apex debug log bodies for Developer Support diagnosis.
 * ApexLog.Body is not queryable via SOQL - it requires a Tooling API callout.
 * Uses the Tooling_API_Self_Callout Named Credential (OAuth 2.0 Client
 * Credentials against an External Client App), same pattern as
 * DeveloperSupportCodeSearchAction, rather than UserInfo.getSessionId():
 * this action's real caller is the async developer-support Queueable
 * pipeline (DeveloperSupportDiagnosisFinalizer), and getSessionId() returns
 * null in batch/future/queueable context, so a session-based callout can
 * never succeed there.
 */
public with sharing class DeveloperSupportLogAction {
    private static final Integer DEFAULT_MAX_LOGS = 3;
    private static final Integer HARD_MAX_LOGS = 5;
    private static final Integer BODY_CHAR_LIMIT = 4000;
    private static final String TOOLING_API_VERSION = 'v62.0';
    private static final String NAMED_CREDENTIAL_ENDPOINT = 'callout:Tooling_API_Self_Callout';

    private static List<ProblemAnalyzerLog__c> pendingFailureLogs = new List<ProblemAnalyzerLog__c>();

    public class Request {
        @InvocableVariable(required=true)
        public Id caseId;

        @InvocableVariable
        public Integer maxLogs;
    }

    public class Response {
        @InvocableVariable
        public Id caseId;

        @InvocableVariable
        public Boolean found;

        @InvocableVariable
        public String logSummary;

        @InvocableVariable
        public String errorMessage;
    }

    @InvocableMethod(
        label='Fetch Recent Apex Debug Logs'
        description='Fetches recent Apex debug log bodies via the Tooling API to help diagnose a technical issue on a Case.'
    )
    public static List<Response> fetchRecentLogs(List<Request> requests) {
        List<Response> responses = new List<Response>();
        for (Request request : requests) {
            responses.add(fetchForRequest(request));
        }
        flushFailureLogs();
        return responses;
    }

    private static Response fetchForRequest(Request request) {
        Response response = new Response();
        response.caseId = request != null ? request.caseId : null;
        response.found = false;

        if (request == null || request.caseId == null) {
            response.errorMessage = 'No Case Id was provided, so no logs could be looked up.';
            return response;
        }

        Integer maxLogs = request.maxLogs == null ? DEFAULT_MAX_LOGS : Math.min(request.maxLogs, HARD_MAX_LOGS);

        List<ApexLog> logs;
        try {
            logs = [
                SELECT Id, Operation, Status, StartTime, DurationMilliseconds, LogLength
                FROM ApexLog
                ORDER BY StartTime DESC
                LIMIT :maxLogs
            ];
        } catch (Exception e) {
            response.errorMessage = 'Could not query recent Apex debug logs: ' + e.getMessage();
            logFailure('Could not query recent Apex debug logs for Case ' + request.caseId + ': ' + e.getMessage());
            return response;
        }

        if (logs.isEmpty()) {
            response.errorMessage = 'No recent Apex debug logs were found in this org.';
            return response;
        }

        List<String> logSections = new List<String>();
        for (ApexLog logRecord : logs) {
            logSections.add(formatLogSection(logRecord, request.caseId));
        }

        response.found = true;
        response.logSummary = String.join(logSections, '\n\n');
        return response;
    }

    private static String formatLogSection(ApexLog logRecord, Id caseId) {
        String header = logRecord.Operation + ' | ' + logRecord.Status
            + ' | ' + logRecord.StartTime.format()
            + ' | ' + logRecord.DurationMilliseconds + 'ms';

        String body = fetchLogBody(logRecord.Id, caseId);
        if (body == null) {
            return header + '\n(log body unavailable)';
        }
        if (body.length() > BODY_CHAR_LIMIT) {
            body = body.substring(0, BODY_CHAR_LIMIT) + '\n... [truncated]';
        }
        return header + '\n' + body;
    }

    private static String fetchLogBody(Id logId, Id caseId) {
        String endpoint = NAMED_CREDENTIAL_ENDPOINT + '/services/data/' + TOOLING_API_VERSION
            + '/tooling/sobjects/ApexLog/' + logId + '/Body';

        HttpRequest req = new HttpRequest();
        req.setEndpoint(endpoint);
        req.setMethod('GET');
        req.setTimeout(20000);

        try {
            HttpResponse res = new Http().send(req);
            if (res.getStatusCode() == 200) {
                return res.getBody();
            }
            logFailure('Tooling API returned status ' + res.getStatusCode() +
                ' fetching body for ApexLog ' + logId + ' (Case ' + caseId + '). Body: ' + truncate(res.getBody(), 500));
            return null;
        } catch (Exception e) {
            logFailure('Tooling API callout failed fetching body for ApexLog ' + logId +
                ' (Case ' + caseId + '): ' + e.getMessage() + ' at line ' + e.getLineNumber());
            return null;
        }
    }

    private static void logFailure(String message) {
        pendingFailureLogs.add(new ProblemAnalyzerLog__c(Error_Message__c = truncate(message, 32768)));
    }

    private static void flushFailureLogs() {
        if (pendingFailureLogs.isEmpty()) {
            return;
        }
        try {
            Database.insert(pendingFailureLogs, false);
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'DeveloperSupportLogAction: failed to write failure logs - ' + e.getMessage());
        }
        pendingFailureLogs.clear();
    }

    private static String truncate(String s, Integer maxLen) {
        if (s == null) {
            return null;
        }
        return s.length() > maxLen ? s.substring(0, maxLen) : s;
    }
}