import { LightningElement, api, wire } from 'lwc';
import { getRecord, updateRecord, notifyRecordUpdateAvailable } from 'lightning/uiRecordApi';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import { refreshApex } from '@salesforce/apex';
import { NavigationMixin } from 'lightning/navigation';
import getAffectedComponents from '@salesforce/apex/DeveloperSupportCaseViewController.getAffectedComponents';
import getCaseActivity from '@salesforce/apex/DeveloperSupportCaseViewController.getCaseActivity';

const FIELDS = [
    'Case.CaseNumber',
    'Case.Subject',
    'Case.Description',
    'Case.OwnerId',
    'Case.Owner.Name',
    'Case.LastModifiedDate',
    'Case.Severity__c',
    'Case.Resolution_Status__c',
    'Case.Automation_Eligibility__c',
    'Case.Issue_Category__c',
    'Case.Component__c',
    'Case.Expected_Behavior__c',
    'Case.Actual_Behavior__c',
    'Case.Reproduction_Steps__c',
    'Case.Source_Language__c',
    'Case.Conversation_Summary__c',
    'Case.Agent_Diagnosis__c',
    'Case.Root_Cause_Hypothesis__c',
    'Case.Suggested_Fix__c',
    'Case.Agent_Confidence__c',
    'Case.Agent_Action_Summary__c',
    'Case.Evidence_References__c',
    'Case.Diagnosis_Feedback__c'
];

export default class TestyIssueResolutionHub extends NavigationMixin(LightningElement) {
    @api recordId;
    record;
    errorMessage;
    components = [];
    componentsLoaded = false;
    componentsResult;
    timeline = [];
    files = [];
    activityResult;

    @wire(getRecord, { recordId: '$recordId', fields: FIELDS })
    wiredCase({ data, error }) {
        if (data) {
            this.record = data;
            this.errorMessage = undefined;
        } else if (error) {
            this.errorMessage = 'Unable to load this case.';
        }
    }

    get lastModified() {
        return this.record?.fields?.LastModifiedDate?.value;
    }

    // lastModified is passed as a cache key so the list reloads once the background
    // diagnosis pipeline updates the Case.
    @wire(getAffectedComponents, { caseId: '$recordId', cacheKey: '$lastModified' })
    wiredComponents(result) {
        this.componentsResult = result;
        if (result.data) {
            this.components = result.data;
            this.componentsLoaded = true;
        } else if (result.error) {
            this.components = [];
            this.componentsLoaded = true;
        }
    }

    @wire(getCaseActivity, { caseId: '$recordId', cacheKey: '$lastModified' })
    wiredActivity(result) {
        this.activityResult = result;
        if (result.data) {
            this.timeline = result.data.timeline || [];
            this.files = (result.data.files || []).map((file) => ({ ...file, sizeLabel: this.formatSize(file.sizeBytes) }));
        } else if (result.error) {
            this.timeline = [];
            this.files = [];
        }
    }

    get hasTimeline() {
        return this.timeline.length > 0;
    }

    get hasFiles() {
        return this.files.length > 0;
    }

    get fileCount() {
        return this.files.length;
    }

    formatSize(bytes) {
        if (!bytes && bytes !== 0) {
            return '';
        }
        return bytes < 1024 ? `${bytes} B` : `${(bytes / 1024).toFixed(1)} KB`;
    }

    // Agent_Confidence__c is stored as a 0-1 fraction (0.2 = 20%).
    get confidencePercent() {
        const value = this.record?.fields?.Agent_Confidence__c?.value;
        if (value === null || value === undefined) {
            return null;
        }
        return Math.round((value <= 1 ? value * 100 : value));
    }

    get confidenceLabel() {
        const pct = this.confidencePercent;
        if (pct === null) {
            return 'Confidence: n/a';
        }
        const level = pct >= 70 ? 'High' : pct >= 40 ? 'Medium' : 'Low';
        return `${level} confidence (${pct}%)`;
    }

    // Plain-language next step derived from the diagnosis outcome, so the reader
    // knows who acts next without interpreting the picklist values.
    get nextStepRecommendation() {
        const eligibility = this.record?.fields?.Automation_Eligibility__c?.value;
        const status = this.record?.fields?.Resolution_Status__c?.value;
        const pct = this.confidencePercent;
        if (status === 'Closed') {
            return 'This Case is closed. No further action needed.';
        }
        if (status === 'Agent Resolved') {
            return 'The agent marked this resolved. Confirm with the customer, then close the Case.';
        }
        if (pct !== null && pct < 40) {
            return 'The AI could not confirm a root cause. A developer should reproduce the issue, capture the failing transaction in debug logs, and check the components listed below.';
        }
        if (eligibility === 'Safe to automate') {
            return 'Low-risk fix identified. A developer should review the suggested fix below and apply it.';
        }
        if (eligibility === 'Suggest only') {
            return 'A likely fix is identified. A developer should verify it in a sandbox before applying.';
        }
        return 'A developer should review the root cause and affected components below, then apply and test the suggested fix.';
    }

    handlePreviewFile(event) {
        this[NavigationMixin.Navigate]({
            type: 'standard__namedPage',
            attributes: { pageName: 'filePreview' },
            state: { selectedRecordId: event.currentTarget.dataset.id }
        });
    }

    handleDownloadFile(event) {
        window.open(event.currentTarget.dataset.url, '_blank');
    }

    get hasComponents() {
        return this.components.length > 0;
    }

    get isDiagnosisPending() {
        return Boolean(this.record) && !this.record.fields?.Agent_Diagnosis__c?.value;
    }

    get noComponentsMessage() {
        if (!this.componentsLoaded) {
            return 'Loading affected components...';
        }
        return this.isDiagnosisPending
            ? 'Affected components will be listed once the automated diagnosis finishes.'
            : 'The diagnosis could not tie this issue to a specific Apex class, trigger, Flow, or LWC. See the evidence below and the attached technical evidence file.';
    }

    get componentSummary() {
        return this.hasComponents
            ? this.components.map((c) => `${c.componentType}: ${c.name}`).join(', ')
            : this.component;
    }

    async handleRefresh() {
        await notifyRecordUpdateAvailable([{ recordId: this.recordId }]);
        const pending = [this.componentsResult, this.activityResult].filter(Boolean).map((r) => refreshApex(r));
        await Promise.all(pending);
    }

    getValue(fieldName) {
        return this.record?.fields?.[fieldName]?.value || 'Not available';
    }

    get caseNumber() { return this.getValue('CaseNumber'); }
    get subject() { return this.getValue('Subject'); }
    get description() { return this.getValue('Description'); }
    get ownerName() { return this.record?.fields?.Owner?.displayValue || this.record?.fields?.Owner?.value?.fields?.Name?.value || 'Not available'; }
    get severity() { return this.getValue('Severity__c'); }
    get resolutionStatus() { return this.getValue('Resolution_Status__c'); }
    get automationEligibility() { return this.getValue('Automation_Eligibility__c'); }
    get issueCategory() { return this.getValue('Issue_Category__c'); }
    get component() { return this.getValue('Component__c'); }
    get expectedBehavior() { return this.getValue('Expected_Behavior__c'); }
    get actualBehavior() { return this.getValue('Actual_Behavior__c'); }
    get reproductionSteps() { return this.getValue('Reproduction_Steps__c'); }
    get sourceLanguage() { return this.getValue('Source_Language__c'); }
    get conversationSummary() { return this.getValue('Conversation_Summary__c'); }
    get diagnosis() { return this.getValue('Agent_Diagnosis__c'); }
    get rootCauseHypothesis() { return this.getValue('Root_Cause_Hypothesis__c'); }
    get suggestedFix() { return this.getValue('Suggested_Fix__c'); }
    get confidence() { return this.confidencePercent === null ? 'Not available' : this.confidencePercent; }
    get actionSummary() { return this.getValue('Agent_Action_Summary__c'); }
    get evidenceReferences() { return this.getValue('Evidence_References__c'); }

    get handoffBrief() {
        return [
            `Case: ${this.caseNumber}`,
            `Severity: ${this.severity}`,
            `Category: ${this.issueCategory}`,
            `Affected components: ${this.componentSummary}`,
            `Summary: ${this.conversationSummary}`,
            `Diagnosis: ${this.diagnosis}`,
            `Root-cause hypothesis: ${this.rootCauseHypothesis}`,
            `Suggested fix: ${this.suggestedFix}`,
            `Evidence: ${this.evidenceReferences}`
        ].join('\n');
    }

    async copyHandoffBrief() {
        try {
            await navigator.clipboard.writeText(this.handoffBrief);
            this.showToast('Copied', 'The developer handoff brief is on your clipboard.', 'success');
        } catch {
            this.showToast('Copy failed', 'The handoff brief could not be copied.', 'error');
        }
    }

    async sendToDeveloperReview() {
        try {
            await updateRecord({
                fields: {
                    Id: this.recordId,
                    Resolution_Status__c: 'Developer Review',
                    Automation_Eligibility__c: 'Human required'
                }
            });
            this.showToast('Sent to developer review', 'The case now requires developer review.', 'success');
        } catch {
            this.showToast('Update failed', 'The case could not be moved to developer review.', 'error');
        }
    }

    get diagnosisFeedback() {
        return this.record?.fields?.Diagnosis_Feedback__c?.value;
    }

    get isFeedbackCorrect() {
        return this.diagnosisFeedback === 'Correct';
    }

    get isFeedbackIncorrect() {
        return this.diagnosisFeedback === 'Incorrect';
    }

    get correctButtonVariant() {
        return this.isFeedbackCorrect ? 'brand' : 'neutral';
    }

    get incorrectButtonVariant() {
        return this.isFeedbackIncorrect ? 'destructive' : 'neutral';
    }

    // Stored on the Case (history-tracked) so diagnosis accuracy can be reported on.
    async handleFeedback(event) {
        const feedback = event.currentTarget.dataset.value;
        try {
            await updateRecord({ fields: { Id: this.recordId, Diagnosis_Feedback__c: feedback } });
            this.showToast('Thanks for the feedback', `Diagnosis marked as ${feedback.toLowerCase()}.`, 'success');
            if (this.activityResult) {
                await refreshApex(this.activityResult);
            }
        } catch {
            this.showToast('Feedback not saved', 'The diagnosis feedback could not be saved.', 'error');
        }
    }

    showToast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }
}