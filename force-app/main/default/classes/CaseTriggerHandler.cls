/**
 * Handles Case trigger events for Cases created by Testy's Einstein Agent
 * intake. Human-created and other integration-created Cases are untouched.
 */
public with sharing class CaseTriggerHandler {
    private static final Id DEVELOPER_USER_ID = '005hg000000rpZ3AAI';
    private static Boolean testyContextEvaluated = false;
    private static Boolean testyContext = false;

    public static void handleBeforeInsert(List<Case> newCases) {
        if (!isTestyContext()) {
            return;
        }
        for (Case c : newCases) {
            c.OwnerId = DEVELOPER_USER_ID;
        }
    }

    public static void handleAfterInsert(List<Case> newCases) {
        if (Test.isRunningTest() || !isTestyContext()) {
            return;
        }
        Set<Id> newCaseIds = new Set<Id>();
        for (Case c : newCases) {
            newCaseIds.add(c.Id);
        }
        if (!newCaseIds.isEmpty()) {
            System.enqueueJob(new DeveloperSupportAutoDiagnosisQueueable(newCaseIds));
        }
    }

    private static Boolean isTestyContext() {
        if (testyContextEvaluated) {
            return testyContext;
        }
        testyContextEvaluated = true;
        try {
            User runningUser = [
                SELECT UserType, Username
                FROM User
                WHERE Id = :UserInfo.getUserId()
                LIMIT 1
            ];
            testyContext = runningUser.UserType == 'EinsteinAgent'
                || (runningUser.Username != null && runningUser.Username.toLowerCase().startsWith('testy@'));
        } catch (Exception e) {
            testyContext = false;
        }
        return testyContext;
    }
}