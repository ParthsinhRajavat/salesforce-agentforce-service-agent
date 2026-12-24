public with sharing class InvestigateCaseService {

    /* ── Request / Response ── */

    public class Request {
        @InvocableVariable(required=true description='The Case Id to investigate.')
        public Id caseId;

        @InvocableVariable(description='Optional extra context from the conversation to guide the search.')
        public String additionalContext;
    }

    public class Response {
        @InvocableVariable public Boolean   found;
        @InvocableVariable public String    caseNumber;
        @InvocableVariable public String    affectedFeature;
        @InvocableVariable public String    componentsFound;
        @InvocableVariable public String    rootCauseHypothesis;
        @InvocableVariable public String    evidence;
        @InvocableVariable public Decimal   confidence;
        @InvocableVariable public String    recommendedFix;
        @InvocableVariable public String    verificationSteps;
        @InvocableVariable public String    resolutionStatus;
        @InvocableVariable public String    developerHandoff;
    }

    /* helper for tracked matches */
    private class ComponentMatch {
        String componentType;   // ApexClass, ApexTrigger, Flow, CustomObject, CustomField, LWC
        String componentName;
        String matchReason;     // why this matched
        String snippet;         // code/config excerpt if available
    }

    /* ── Entry Point ── */

    @InvocableMethod(
        label='Investigate Case Issue'
        description='Reads a Case, searches real org metadata (Apex, Triggers, LWC, Flows, Objects, Fields) to trace the issue, identifies root cause, and updates the Case with findings.'
    )
    public static List<Response> investigate(List<Request> requests) {
        if (requests == null || requests.isEmpty()) {
            return new List<Response>();
        }
        Request req = requests[0];
        Response resp = new Response();

        // 1. Read the Case
        Case c = queryCase(req.caseId);
        if (c == null) {
            resp.found = false;
            resp.resolutionStatus = 'Error';
            resp.developerHandoff = 'Case not found for Id: ' + req.caseId;
            return new List<Response>{ resp };
        }
        resp.caseNumber = c.CaseNumber;

        // 2. Build keyword set from Case + optional context
        Set<String> keywords = extractKeywords(c, req.additionalContext);

        // 3. Search org metadata
        List<ComponentMatch> matches = new List<ComponentMatch>();
        matches.addAll(searchApexClasses(keywords));
        matches.addAll(searchApexTriggers(keywords));
        matches.addAll(searchFlows(keywords));
        matches.addAll(searchCustomObjects(keywords));
        matches.addAll(searchCaseRelatedFields(c));

        // 4. Try Tooling API for code-body search (deeper analysis)
        try {
            matches.addAll(searchIntegrations(keywords));
            matches.addAll(searchCodeBodies(keywords));
        } catch (Exception e) {
            // Tooling API unavailable — continue with SOQL-only results
        }

        // 5. Compile findings
        resp.found            = true;
        resp.affectedFeature  = determineFeature(c, matches);
        resp.componentsFound  = formatComponents(matches);
        resp.evidence         = formatEvidence(matches);
        resp.rootCauseHypothesis = assessRootCause(c, matches, keywords);
        resp.confidence       = calculateConfidence(matches);
        resp.recommendedFix   = generateRecommendation(c, matches);
        resp.verificationSteps = generateVerification(c, matches);
        resp.resolutionStatus = resp.confidence >= 0.75 ? 'Investigated' : 'Developer Review';
        resp.developerHandoff = generateHandoff(c, matches, resp);

        // 6. Update Case with findings
        updateCase(c, resp);

        return new List<Response>{ resp };
    }

    /* ── Case Query ── */

    private static Case queryCase(Id caseId) {
        List<String> fields = new List<String>{
            'Id', 'CaseNumber', 'Subject', 'Description', 'Priority', 'Status', 'Type',
            'Origin', 'CreatedDate'
        };
        Map<String, Schema.SObjectField> caseFields = Schema.sObjectType.Case.fields.getMap();
        for (String fieldName : caseFields.keySet()) {
            if (fieldName.endsWith('__c')) {
                fields.add(fieldName);
            }
        }
        String soql = 'SELECT ' + String.join(fields, ', ') + ' FROM Case WHERE Id = :caseId LIMIT 1';
        List<Case> cases = Database.query(soql);
        return cases.isEmpty() ? null : cases[0];
    }

    /* ── Keyword Extraction ── */

    private static Set<String> extractKeywords(Case c, String additionalContext) {
        Set<String> keywords = new Set<String>();
        String raw = safeStr(c.Subject) + ' ' + safeStr(c.Description) + ' ' + safeStr(additionalContext);

        // Add Component__c and Issue_Category__c if present
        if (c.get('Component__c') != null) {
            keywords.add(((String) c.get('Component__c')).trim());
        }
        if (c.get('Issue_Category__c') != null) {
            keywords.add(((String) c.get('Issue_Category__c')).trim());
        }
        if (c.Type != null) {
            keywords.add(c.Type.trim());
        }

        // Parse raw text for meaningful terms
        raw = raw.replaceAll('[^a-zA-Z0-9_. ]', ' ');
        for (String word : raw.split('\\s+')) {
            word = word.trim();
            if (word.length() < 3) continue;
            String lower = word.toLowerCase();
            // Skip common stop words
            if (STOP_WORDS.contains(lower)) continue;
            // Keep CamelCase words, words with underscores, or words with __c
            if (word.contains('__c') || word.contains('__') || word.contains('_') ||
                (word.length() > 3 && word != word.toLowerCase())) {
                keywords.add(word);
            }
            // Keep longer words that might be identifiers
            if (word.length() >= 5 && !GENERIC_WORDS.contains(lower)) {
                keywords.add(word);
            }
        }

        // Also look for Apex-style class names (e.g. CaseCreationService)
        Pattern classPattern = Pattern.compile('\\b([A-Z][a-zA-Z0-9]{4,})\\b');
        Matcher m = classPattern.matcher(safeStr(c.Subject) + ' ' + safeStr(c.Description) + ' ' + safeStr(additionalContext));
        while (m.find()) {
            keywords.add(m.group(1));
        }

        return keywords;
    }

    /* ── Metadata Searches ── */

    private static List<ComponentMatch> searchApexClasses(Set<String> keywords) {
        List<ComponentMatch> matches = new List<ComponentMatch>();
        if (keywords.isEmpty()) return matches;

        Set<String> likeFilters = buildLikeFilters(keywords);
        String whereClause = buildWhereClause('Name', likeFilters);
        if (String.isBlank(whereClause)) return matches;

        String soql = 'SELECT Id, Name, NamespacePrefix, Status, ApiVersion, LengthWithoutComments, ' +
                      'CreatedDate, LastModifiedDate FROM ApexClass WHERE ' + whereClause +
                      ' AND NamespacePrefix = null ORDER BY LastModifiedDate DESC LIMIT 20';
        try {
            for (ApexClass ac : Database.query(soql)) {
                ComponentMatch cm = new ComponentMatch();
                cm.componentType = 'ApexClass';
                cm.componentName = ac.Name;
                cm.matchReason = 'Class name matches keyword search';
                cm.snippet = 'API v' + ac.ApiVersion + ', ' + ac.LengthWithoutComments + ' chars, Status: ' + ac.Status +
                             ', Last Modified: ' + ac.LastModifiedDate.format();
                matches.add(cm);
            }
        } catch (Exception e) {
            // ApexClass not queryable in this context
        }
        return matches;
    }

    private static List<ComponentMatch> searchApexTriggers(Set<String> keywords) {
        List<ComponentMatch> matches = new List<ComponentMatch>();
        if (keywords.isEmpty()) return matches;

        Set<String> likeFilters = buildLikeFilters(keywords);
        String whereClause = buildWhereClause('Name', likeFilters);
        if (String.isBlank(whereClause)) return matches;

        String soql = 'SELECT Id, Name, TableEnumOrId, Status, ApiVersion, LengthWithoutComments ' +
                      'FROM ApexTrigger WHERE ' + whereClause +
                      ' AND NamespacePrefix = null ORDER BY Name LIMIT 20';
        try {
            for (ApexTrigger at : Database.query(soql)) {
                ComponentMatch cm = new ComponentMatch();
                cm.componentType = 'ApexTrigger';
                cm.componentName = at.Name;
                cm.matchReason = 'Trigger name matches; fires on ' + at.TableEnumOrId;
                cm.snippet = 'Object: ' + at.TableEnumOrId + ', API v' + at.ApiVersion + ', Status: ' + at.Status;
                matches.add(cm);
            }
        } catch (Exception e) {
            // ApexTrigger not queryable in this context
        }
        return matches;
    }

    private static List<ComponentMatch> searchFlows(Set<String> keywords) {
        List<ComponentMatch> matches = new List<ComponentMatch>();
        if (keywords.isEmpty()) return matches;

        Set<String> likeFilters = buildLikeFilters(keywords);
        String whereClause = buildWhereClause('ApiName', likeFilters);
        String labelClause = buildWhereClause('Label', likeFilters);
        if (String.isBlank(whereClause) && String.isBlank(labelClause)) return matches;

        String combined = String.isNotBlank(whereClause) ? whereClause : labelClause;

        String soql = 'SELECT Id, ApiName, Label, ProcessType, IsActive ' +
                      'FROM FlowDefinitionView WHERE ' + combined + ' LIMIT 20';
        try {
            for (SObject fd : Database.query(soql)) {
                ComponentMatch cm = new ComponentMatch();
                cm.componentType = 'Flow';
                cm.componentName = (String) fd.get('ApiName');
                cm.matchReason = 'Flow name/label matches keywords';
                cm.snippet = 'Label: ' + fd.get('Label') + ', Type: ' + fd.get('ProcessType') +
                             ', Active: ' + fd.get('IsActive');
                matches.add(cm);
            }
        } catch (Exception e) {
            // FlowDefinitionView not queryable
        }
        return matches;
    }

    private static List<ComponentMatch> searchCustomObjects(Set<String> keywords) {
        List<ComponentMatch> matches = new List<ComponentMatch>();
        // Use Schema describe for custom objects
        Map<String, Schema.SObjectType> globalDescribe = Schema.getGlobalDescribe();
        for (String keyword : keywords) {
            String lowerKw = keyword.toLowerCase();
            for (String objName : globalDescribe.keySet()) {
                if (!objName.endsWith('__c')) continue; // only custom objects
                String cleanName = objName.replace('__c', '').toLowerCase();
                if (cleanName.contains(lowerKw) || lowerKw.contains(cleanName)) {
                    Schema.DescribeSObjectResult objectDesc = globalDescribe.get(objName).getDescribe();
                    ComponentMatch cm = new ComponentMatch();
                    cm.componentType = 'CustomObject';
                    cm.componentName = objectDesc.getName();
                    cm.matchReason = 'Custom object name matches keyword: ' + keyword;
                    cm.snippet = 'Label: ' + objectDesc.getLabel() + ', ' + objectDesc.fields.getMap().size() + ' fields';
                    matches.add(cm);
                    break; // one match per object
                }
            }
        }
        return matches;
    }

    private static List<ComponentMatch> searchCaseRelatedFields(Case c) {
        List<ComponentMatch> matches = new List<ComponentMatch>();
        // Show custom fields that are populated on this Case
        Map<String, Schema.SObjectField> caseFields = Schema.sObjectType.Case.fields.getMap();
        for (String fieldName : caseFields.keySet()) {
            if (!fieldName.endsWith('__c')) continue;
            Schema.DescribeFieldResult fd = caseFields.get(fieldName).getDescribe();
            try {
                Object val = c.get(fieldName);
                if (val != null && String.isNotBlank(String.valueOf(val))) {
                    ComponentMatch cm = new ComponentMatch();
                    cm.componentType = 'CustomField';
                    cm.componentName = 'Case.' + fd.getName();
                    cm.matchReason = 'Populated on this Case';
                    cm.snippet = fd.getLabel() + ' = ' + String.valueOf(val);
                    matches.add(cm);
                }
            } catch (Exception e) {
                // field not queried
            }
        }
        return matches;
    }

    /* ── Tooling API (code body search) ── */

    private static List<ComponentMatch> searchIntegrations(Set<String> keywords) {
        List<ComponentMatch> matches = new List<ComponentMatch>();
        Integer keywordCount = 0;
        for (String keyword : keywords) {
            if (keyword.length() < 4) continue;
            String safeKw = String.escapeSingleQuotes(keyword);
            for (String metadataType : new List<String>{'NamedCredential', 'ExternalDataSource', 'AuthProvider', 'ConnectedApplication'}) {
                String soql = 'SELECT Id, DeveloperName, MasterLabel FROM ' + metadataType +
                    ' WHERE DeveloperName LIKE \'%' + safeKw + '%\' LIMIT 5';
                String result = toolingApiQuery(URL.getOrgDomainUrl().toExternalForm(), UserInfo.getSessionId(), soql);
                if (result != null) {
                    matches.addAll(parseToolingResults(result, 'Integration', keyword));
                }
            }
            keywordCount++;
            if (keywordCount >= 2) break;
        }
        return matches;
    }

    private static List<ComponentMatch> searchCodeBodies(Set<String> keywords) {
        List<ComponentMatch> matches = new List<ComponentMatch>();
        String sessionId = UserInfo.getSessionId();
        if (String.isBlank(sessionId)) return matches; // no session available

        String baseUrl = URL.getOrgDomainUrl().toExternalForm();

        // Search Apex class bodies for keywords
        for (String keyword : keywords) {
            if (keyword.length() < 4) continue;
            String safeKw = String.escapeSingleQuotes(keyword);

            // ApexClass body search
            String soql = 'SELECT Id, Name, Body FROM ApexClass ' +
                          'WHERE Body LIKE \'%' + safeKw + '%\' AND NamespacePrefix = null ' +
                          'ORDER BY LastModifiedDate DESC LIMIT 5';
            String result = toolingApiQuery(baseUrl, sessionId, soql);
            if (result != null) {
                matches.addAll(parseToolingResults(result, 'ApexClass', keyword));
            }

            // LightningComponentBundle search
            String lwcSoql = 'SELECT Id, DeveloperName, MasterLabel FROM LightningComponentBundle ' +
                             'WHERE DeveloperName LIKE \'%' + safeKw + '%\' LIMIT 5';
            String lwcResult = toolingApiQuery(baseUrl, sessionId, lwcSoql);
            if (lwcResult != null) {
                matches.addAll(parseToolingResults(lwcResult, 'LWC', keyword));
            }

            if (matches.size() >= 15) break; // cap results
        }
        return matches;
    }

    private static String toolingApiQuery(String baseUrl, String sessionId, String soql) {
        HttpRequest req = new HttpRequest();
        req.setEndpoint(baseUrl + '/services/data/v67.0/tooling/query/?q=' +
                        EncodingUtil.urlEncode(soql, 'UTF-8'));
        req.setMethod('GET');
        req.setHeader('Authorization', 'Bearer ' + sessionId);
        req.setHeader('Content-Type', 'application/json');
        req.setTimeout(10000);

        try {
            HttpResponse res = new Http().send(req);
            if (res.getStatusCode() == 200) {
                return res.getBody();
            }
        } catch (Exception e) {
            // callout failed
        }
        return null;
    }

    private static List<ComponentMatch> parseToolingResults(String jsonBody, String compType, String keyword) {
        List<ComponentMatch> matches = new List<ComponentMatch>();
        try {
            Map<String, Object> parsed = (Map<String, Object>) JSON.deserializeUntyped(jsonBody);
            List<Object> records = (List<Object>) parsed.get('records');
            if (records == null) return matches;
            for (Object rec : records) {
                Map<String, Object> r = (Map<String, Object>) rec;
                ComponentMatch cm = new ComponentMatch();
                cm.componentType = compType;
                cm.componentName = compType == 'LWC' || compType == 'Integration'
                    ? (String) r.get('DeveloperName')
                    : (String) r.get('Name');
                cm.matchReason = 'Code/config contains keyword: ' + keyword;

                // Extract snippet from body if available
                String body = (String) r.get('Body');
                if (body != null) {
                    cm.snippet = extractSnippet(body, keyword);
                } else {
                    cm.snippet = compType == 'LWC'
                        ? 'LWC: ' + r.get('MasterLabel')
                        : compType == 'Integration'
                        ? 'Integration metadata: ' + r.get('MasterLabel')
                        : cm.componentName;
                }
                matches.add(cm);
            }
        } catch (Exception e) {
            // parse error
        }
        return matches;
    }

    private static String extractSnippet(String body, String keyword) {
        Integer idx = body.indexOfIgnoreCase(keyword);
        if (idx < 0) return '(match found in code body)';
        Integer start = Math.max(0, idx - 60);
        Integer endIdx = Math.min(body.length(), idx + keyword.length() + 60);
        String snippet = body.substring(start, endIdx).replaceAll('\\s+', ' ').trim();
        if (start > 0) snippet = '...' + snippet;
        if (endIdx < body.length()) snippet += '...';
        return snippet;
    }

    /* ── Result Compilation ── */

    private static String determineFeature(Case c, List<ComponentMatch> matches) {
        // Use Case Component or Issue Category if available
        String feature = (String) c.get('Component__c');
        if (String.isNotBlank(feature)) return feature;
        feature = (String) c.get('Issue_Category__c');
        if (String.isNotBlank(feature)) return feature;
        if (c.Type != null) return c.Type;
        // Infer from matches
        for (ComponentMatch cm : matches) {
            if (cm.componentType == 'ApexClass' || cm.componentType == 'ApexTrigger') {
                return cm.componentName;
            }
        }
        return 'Unknown';
    }

    private static String formatComponents(List<ComponentMatch> matches) {
        if (matches.isEmpty()) return 'No matching components found in org metadata.';
        List<String> lines = new List<String>();
        Set<String> seen = new Set<String>();
        for (ComponentMatch cm : matches) {
            String key = cm.componentType + ':' + cm.componentName;
            if (seen.contains(key)) continue;
            seen.add(key);
            lines.add('[' + cm.componentType + '] ' + cm.componentName + ' — ' + cm.matchReason);
        }
        return String.join(lines, '\n');
    }

    private static String formatEvidence(List<ComponentMatch> matches) {
        if (matches.isEmpty()) return 'No direct evidence found from metadata search.';
        List<String> lines = new List<String>();
        Set<String> seen = new Set<String>();
        for (ComponentMatch cm : matches) {
            if (String.isBlank(cm.snippet) || seen.contains(cm.componentName)) continue;
            seen.add(cm.componentName);
            lines.add(cm.componentType + ' ' + cm.componentName + ': ' + cm.snippet);
        }
        return lines.isEmpty() ? 'Components matched by name but no code snippets available.' : String.join(lines, '\n');
    }

    private static String assessRootCause(Case c, List<ComponentMatch> matches, Set<String> keywords) {
        if (matches.isEmpty()) {
            return 'No matching Salesforce components found for the reported issue. ' +
                   'The problem may be in configuration, data, or third-party integrations. ' +
                   'Manual investigation by a developer is recommended.';
        }

        List<String> apexMatches = new List<String>();
        List<String> triggerMatches = new List<String>();
        List<String> flowMatches = new List<String>();
        List<String> lwcMatches = new List<String>();

        for (ComponentMatch cm : matches) {
            if (cm.componentType == 'ApexClass') apexMatches.add(cm.componentName);
            else if (cm.componentType == 'ApexTrigger') triggerMatches.add(cm.componentName);
            else if (cm.componentType == 'Flow') flowMatches.add(cm.componentName);
            else if (cm.componentType == 'LWC') lwcMatches.add(cm.componentName);
        }

        String hypothesis = 'Based on metadata analysis, the issue likely involves: ';
        List<String> parts = new List<String>();
        if (!apexMatches.isEmpty()) parts.add('Apex classes (' + String.join(apexMatches, ', ') + ')');
        if (!triggerMatches.isEmpty()) parts.add('Triggers (' + String.join(triggerMatches, ', ') + ')');
        if (!flowMatches.isEmpty()) parts.add('Flows (' + String.join(flowMatches, ', ') + ')');
        if (!lwcMatches.isEmpty()) parts.add('LWC (' + String.join(lwcMatches, ', ') + ')');
        hypothesis += String.join(parts, '; ') + '. ';

        String severity = (String) c.get('Severity__c');
        String issueCategory = (String) c.get('Issue_Category__c');
        if (severity == 'S1 Critical') hypothesis += 'This is a CRITICAL severity issue requiring immediate attention. ';
        if (issueCategory != null) hypothesis += 'Issue category: ' + issueCategory + '. ';

        return hypothesis;
    }

    private static Decimal calculateConfidence(List<ComponentMatch> matches) {
        if (matches.isEmpty()) return 0.2;
        Integer codeBodyMatches = 0;
        Integer nameOnlyMatches = 0;
        for (ComponentMatch cm : matches) {
            if (cm.matchReason != null && cm.matchReason.contains('Code/config contains')) {
                codeBodyMatches++;
            } else if (cm.componentType != 'CustomField') {
                nameOnlyMatches++;
            }
        }
        // Code body matches give higher confidence
        Decimal conf = 0.3;
        conf += Math.min(codeBodyMatches * 0.15, 0.45);
        conf += Math.min(nameOnlyMatches * 0.05, 0.15);
        return Math.min(conf, 0.95);
    }

    private static String generateRecommendation(Case c, List<ComponentMatch> matches) {
        if (matches.isEmpty()) {
            return 'No specific components identified. Recommend:\n' +
                   '1. Review recent deployment history for changes related to the reported area.\n' +
                   '2. Check Apex debug logs for errors around the time of the report.\n' +
                   '3. Verify user permissions and sharing rules.\n' +
                   '4. Check for platform issues on trust.salesforce.com.';
        }

        List<String> recs = new List<String>();
        recs.add('Investigate the following components:');
        Integer i = 1;
        Set<String> seen = new Set<String>();
        for (ComponentMatch cm : matches) {
            if (cm.componentType == 'CustomField') continue;
            String key = cm.componentType + ':' + cm.componentName;
            if (seen.contains(key)) continue;
            seen.add(key);
            recs.add(i + '. Review ' + cm.componentType + ': ' + cm.componentName);
            i++;
            if (i > 6) break;
        }

        String category = (String) c.get('Issue_Category__c');
        if (category == 'Access') {
            recs.add('Check Profile/Permission Set assignments and sharing rules.');
        } else if (category == 'Integration') {
            recs.add('Verify Named Credentials, Connected Apps, and external service endpoints.');
        } else if (category == 'UI') {
            recs.add('Test the affected LWC/page in a sandbox and check browser console for errors.');
        } else if (category == 'Data') {
            recs.add('Check data validation rules, duplicate rules, and trigger logic.');
        } else if (category == 'Performance') {
            recs.add('Review SOQL query efficiency, loop logic, and governor limit usage.');
        }

        return String.join(recs, '\n');
    }

    private static String generateVerification(Case c, List<ComponentMatch> matches) {
        List<String> steps = new List<String>();
        steps.add('1. Enable debug logging for the affected user.');
        steps.add('2. Reproduce the issue using the steps from the Case description.');
        steps.add('3. Review the debug log for errors and unexpected behavior.');
        if (!matches.isEmpty()) {
            steps.add('4. Verify the identified component(s) with unit tests.');
            steps.add('5. Deploy fix to a sandbox first, then production after testing.');
        }
        steps.add(matches.isEmpty() ? '4. Confirm resolution with the reporter.' : '6. Confirm resolution with the reporter.');
        return String.join(steps, '\n');
    }

    private static String generateHandoff(Case c, List<ComponentMatch> matches, Response resp) {
        List<String> handoff = new List<String>();
        handoff.add('=== DEVELOPER HANDOFF ===');
        handoff.add('Case: ' + resp.caseNumber);
        handoff.add('Subject: ' + safeStr(c.Subject));
        handoff.add('Priority: ' + c.Priority + ' | Severity: ' + safeStr((String)c.get('Severity__c')));
        handoff.add('Investigation Confidence: ' + (resp.confidence * 100).setScale(0) + '%');
        handoff.add('');
        if (String.isNotBlank(resp.componentsFound)) {
            handoff.add('COMPONENTS FOUND:');
            handoff.add(resp.componentsFound);
            handoff.add('');
        }
        if (String.isNotBlank(resp.rootCauseHypothesis)) {
            handoff.add('ROOT CAUSE HYPOTHESIS:');
            handoff.add(resp.rootCauseHypothesis);
            handoff.add('');
        }
        handoff.add('RECOMMENDED NEXT STEPS:');
        handoff.add(resp.recommendedFix);
        return String.join(handoff, '\n');
    }

    /* ── Case Update ── */

    private static void updateCase(Case c, Response resp) {
        putIfUpdateable(c, 'Agent_Diagnosis__c', truncate(resp.componentsFound, 131072));
        putIfUpdateable(c, 'Root_Cause_Hypothesis__c', truncate(resp.rootCauseHypothesis, 131072));
        putIfUpdateable(c, 'Suggested_Fix__c', truncate(resp.recommendedFix, 131072));
        putIfUpdateable(c, 'Agent_Confidence__c', resp.confidence);
        putIfUpdateable(c, 'Evidence_References__c', truncate(resp.evidence, 131072));
        putIfUpdateable(c, 'Agent_Action_Summary__c', truncate(resp.developerHandoff, 131072));
        putIfUpdateable(c, 'Resolution_Status__c', resp.resolutionStatus);
        putIfUpdateable(c, 'Automation_Eligibility__c',
            resp.confidence >= 0.75 ? 'Safe to automate' : 'Human required');
        if (String.isNotBlank(resp.affectedFeature)) {
            putIfUpdateable(c, 'Component__c', truncate(resp.affectedFeature, 255));
        }
        try {
            update c;
        } catch (Exception e) {
            // update failed — don't block the response
        }
    }

    /* ── Utilities ── */

    private static Set<String> buildLikeFilters(Set<String> keywords) {
        Set<String> filters = new Set<String>();
        for (String kw : keywords) {
            if (kw.length() >= 4) {
                filters.add('%' + String.escapeSingleQuotes(kw) + '%');
            }
        }
        return filters;
    }

    private static String buildWhereClause(String fieldName, Set<String> likeFilters) {
        if (likeFilters.isEmpty()) return '';
        for (String f : likeFilters) {
            return fieldName + ' LIKE \'' + f + '\'';
        }
        return '';
    }

    private static void putIfUpdateable(SObject record, String fieldName, Object value) {
        if (value == null) return;
        Map<String, Schema.SObjectField> fieldMap = Schema.sObjectType.Case.fields.getMap();
        if (!fieldMap.containsKey(fieldName.toLowerCase())) return;
        Schema.DescribeFieldResult fd = fieldMap.get(fieldName.toLowerCase()).getDescribe();
        if (fd.isUpdateable()) {
            record.put(fieldName, value);
        }
    }

    private static String safeStr(String s) {
        return s == null ? '' : s;
    }

    private static String truncate(String s, Integer maxLen) {
        if (s == null) return null;
        return s.length() > maxLen ? s.substring(0, maxLen) : s;
    }

    private static final Set<String> STOP_WORDS = new Set<String>{
        'the','and','for','are','but','not','you','all','any','can','had','her','was','one',
        'our','out','are','has','his','how','its','may','new','now','old','see','way','who',
        'did','get','got','let','say','she','too','use','with','this','that','have','from',
        'they','been','call','come','each','make','like','long','look','many','most','over',
        'such','take','than','them','then','some','what','when','will','more','also','back',
        'case','into','just','only','very','well','work','does','done','here','help','need',
        'want','user','data','page','test','same','able','info','keep','much','must','seem',
        'sure','tell','went','were','your'
    };

    private static final Set<String> GENERIC_WORDS = new Set<String>{
        'about','after','again','being','could','every','first','found','great','issue',
        'other','their','these','thing','those','under','where','which','while','would',
        'should','please','having','still','there','error','cannot','problem'
    };
}