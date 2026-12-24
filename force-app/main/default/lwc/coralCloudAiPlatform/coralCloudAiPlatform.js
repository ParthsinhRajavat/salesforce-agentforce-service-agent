import { LightningElement } from 'lwc';
import sendVerificationCode from '@salesforce/apex/SupportCenterController.sendVerificationCode';
import verifyCode from '@salesforce/apex/SupportCenterController.verifyCode';
import trackCaseByNumber from '@salesforce/apex/SupportCenterController.trackCaseByNumber';
import getMyCases from '@salesforce/apex/SupportCenterController.getMyCases';
import submitFeedback from '@salesforce/apex/SupportCenterController.submitFeedback';

const GENERIC_ERROR = "Sorry, we couldn't complete that request right now. Please try again.";
const NOT_FOUND_MESSAGE = "We couldn't find a case with that Case Number.";
const UNAUTHORIZED_MESSAGE = 'You are not authorized to view this case.';

function formatDate(value) {
    return value
        ? new Date(value).toLocaleDateString('en-US', { month: 'short', day: '2-digit', year: 'numeric' })
        : '—';
}

export default class CoralCloudAiPlatform extends LightningElement {
    view = 'home';
    banner;
    bannerVariant = 'error';

    /* ---------- Identity verification (shared by Track My Case / My Cases) ---------- */
    isVerified = false;
    verifyStage = 'email'; // 'email' | 'code'
    verifyEmailInput = '';
    verifyCodeInput = '';
    verifyBusy = false;
    verifyError;
    verifyInfo;
    _authenticationKey;
    _customerId;
    _customerType;
    verifiedLabel = '';

    /* ---------- Track My Case ---------- */
    trackCaseNumberInput = '';
    trackedCase;
    trackCaseError;
    trackCaseLoading = false;

    /* ---------- My Cases ---------- */
    myCases = [];
    myCasesLoading = false;
    myCasesError;

    /* ---------- Case detail ---------- */
    selectedCase;

    /* ---------- Feedback ---------- */
    feedbackSubmitted = false;
    feedbackComments = '';

    /* ================= Navigation ================= */

    get isHome() { return this.view === 'home'; }
    get isVerify() { return this.view === 'verify'; }
    get isTrackCase() { return this.view === 'trackCase'; }
    get isMyCases() { return this.view === 'myCases'; }
    get isCaseDetail() { return this.view === 'caseDetail'; }
    get isEmailStage() { return this.verifyStage === 'email'; }

    goHome() { this.view = 'home'; this.clearBanner(); }

    goTrackCase() {
        this.trackCaseError = undefined;
        this.view = 'trackCase';
        this.clearBanner();
    }

    goMyCases() {
        this.view = 'myCases';
        this.clearBanner();
        if (this.isVerified) {
            this.loadMyCases();
        }
    }

    goVerify() {
        this._returnView = this.view === 'verify' ? 'home' : this.view;
        this.view = 'verify';
        this.clearBanner();
    }

    openTestyChat() {
        // Testy already runs as the site's live Embedded Messaging widget (the chat
        // bubble). Re-launching that proven, already-working channel here - rather
        // than re-implementing a second Agentforce client - keeps case creation and
        // chat on the one integration that's actually tested end-to-end.
        try {
            const bootstrap = window.embeddedservice_bootstrap;
            if (bootstrap && bootstrap.utilAPI && typeof bootstrap.utilAPI.launchChat === 'function') {
                bootstrap.utilAPI.launchChat();
                return;
            }
            const widgetButton = document.querySelector(
                '.embeddedMessagingConversationButton, [data-id="embedded-messaging-launcher-button"], .helpButton'
            );
            if (widgetButton) {
                widgetButton.click();
                return;
            }
        } catch (e) {
            // fall through to the on-page hint below
        }
        this.showBanner('Look for the chat bubble in the corner of your screen to talk to Testy.', 'warning');
    }

    /* ================= Verification ================= */

    handleEmailInputChange(event) {
        this.verifyEmailInput = event.target.value;
    }

    handleCodeInputChange(event) {
        this.verifyCodeInput = event.target.value;
    }

    async sendCode() {
        if (!this.verifyEmailInput || !this.verifyEmailInput.trim()) {
            this.verifyError = 'Please enter your email address.';
            return;
        }
        this.verifyBusy = true;
        this.verifyError = undefined;
        this.verifyInfo = undefined;
        try {
            const result = await sendVerificationCode({ customerToVerify: this.verifyEmailInput.trim() });
            if (result.codeSent) {
                this._authenticationKey = result.authenticationKey;
                this._customerId = result.customerId;
                this._customerType = result.customerType;
                this.verifyCodeInput = '';
                this.verifyStage = 'code';
                this.verifyInfo = result.verificationMessage;
            } else {
                // Resend cooldown or an unresolvable email - either way the previous
                // authenticationKey (if any) is still the one to verify against.
                this.verifyInfo = result.verificationMessage;
                if (this.verifyStage !== 'code') {
                    this.verifyStage = 'code';
                }
            }
        } catch (e) {
            this.verifyError = GENERIC_ERROR;
        } finally {
            this.verifyBusy = false;
        }
    }

    async confirmCode() {
        if (!this.verifyCodeInput || !this.verifyCodeInput.trim()) {
            this.verifyError = 'Please enter the verification code.';
            return;
        }
        this.verifyBusy = true;
        this.verifyError = undefined;
        this.verifyInfo = undefined;
        try {
            const result = await verifyCode({
                authenticationKey: this._authenticationKey,
                customerCode: this.verifyCodeInput.trim(),
                customerId: this._customerId,
                customerType: this._customerType
            });
            if (result.isVerified) {
                this.isVerified = true;
                this.verifiedLabel = this.verifyEmailInput.trim();
                this.view = this._returnView || 'home';
                if (this.view === 'myCases') {
                    this.loadMyCases();
                }
            } else {
                this.verifyError = result.messageAfterVerification || 'That code is invalid or has expired.';
            }
        } catch (e) {
            this.verifyError = GENERIC_ERROR;
        } finally {
            this.verifyBusy = false;
        }
    }

    resendCode() {
        this.verifyStage = 'email';
        this.verifyCodeInput = '';
        this.verifyError = undefined;
        this.verifyInfo = undefined;
    }

    /* ================= Track My Case ================= */

    handleTrackCaseNumberChange(event) {
        this.trackCaseNumberInput = event.target.value;
    }

    async trackCase() {
        if (!this.trackCaseNumberInput || !this.trackCaseNumberInput.trim()) {
            this.trackCaseError = 'Please enter a Case Number.';
            return;
        }
        if (!this.isVerified) {
            this.goVerify();
            return;
        }
        this.trackCaseLoading = true;
        this.trackCaseError = undefined;
        this.trackedCase = undefined;
        try {
            const result = await trackCaseByNumber({
                caseNumber: this.trackCaseNumberInput.trim(),
                verifiedContactId: this._customerId,
                verifiedEmail: this.verifiedLabel
            });
            if (result.status === 'FOUND') {
                this.trackedCase = this.decorateCase(result.caseInfo);
                this.feedbackSubmitted = false;
                this.feedbackComments = '';
            } else if (result.status === 'UNAUTHORIZED') {
                this.trackCaseError = UNAUTHORIZED_MESSAGE;
            } else {
                this.trackCaseError = NOT_FOUND_MESSAGE;
            }
        } catch (e) {
            this.trackCaseError = GENERIC_ERROR;
        } finally {
            this.trackCaseLoading = false;
        }
    }

    viewTrackedCaseDetails() {
        this.selectedCase = this.trackedCase;
        this.view = 'caseDetail';
    }

    /* ================= My Cases ================= */

    async loadMyCases() {
        this.myCasesLoading = true;
        this.myCasesError = undefined;
        try {
            const results = await getMyCases({ verifiedContactId: this._customerId });
            this.myCases = (results || []).map((c) => this.decorateCase(c));
        } catch (e) {
            this.myCasesError = GENERIC_ERROR;
        } finally {
            this.myCasesLoading = false;
        }
    }

    get hasMyCases() {
        return this.myCases && this.myCases.length > 0;
    }

    handleViewCase(event) {
        const caseNumber = event.currentTarget.dataset.caseNumber;
        this.selectedCase = this.myCases.find((c) => c.caseNumber === caseNumber);
        this.view = 'caseDetail';
    }

    backFromDetail() {
        this.view = this.myCases.some((c) => c.caseNumber === this.selectedCase?.caseNumber) ? 'myCases' : 'trackCase';
    }

    /* ================= Feedback ================= */

    handleFeedbackComments(event) {
        this.feedbackComments = event.target.value;
    }

    async sendFeedback(event) {
        const helpful = event.currentTarget.dataset.helpful === 'true';
        const caseNumber = this.trackedCase?.caseNumber || this.selectedCase?.caseNumber;
        try {
            await submitFeedback({ caseNumber, helpful, comments: this.feedbackComments });
        } catch (e) {
            // Feedback is best-effort - do not block or alarm the customer if logging it fails.
        }
        this.feedbackSubmitted = true;
    }

    /* ================= Shared helpers ================= */

    decorateCase(c) {
        return {
            ...c,
            createdLabel: formatDate(c.createdDate),
            lastModifiedLabel: formatDate(c.lastModifiedDate),
            statusClass: c.status === 'Closed' ? 'slds-theme_success' : 'slds-theme_info'
        };
    }

    showBanner(message, variant) {
        this.banner = message;
        this.bannerVariant = variant || 'error';
    }

    clearBanner() {
        this.banner = undefined;
    }
}