import { LightningElement, wire } from 'lwc';
import { refreshApex } from '@salesforce/apex';
import getDashboardData from '@salesforce/apex/TestyOpsConsoleController.getDashboardData';

const DATE_TYPE_ATTRS = { year: 'numeric', month: 'short', day: '2-digit' };
const DATETIME_TYPE_ATTRS = { year: 'numeric', month: 'short', day: '2-digit', hour: '2-digit', minute: '2-digit' };

// Case # opens the Case record directly instead of making users copy the number and search for it.
const CASE_LINK_COLUMN = {
    label: 'Case #',
    fieldName: 'caseUrl',
    type: 'url',
    typeAttributes: { label: { fieldName: 'caseNumber' }, target: '_self' },
    initialWidth: 110
};

const CASE_COLUMNS = [
    CASE_LINK_COLUMN,
    { label: 'Subject', fieldName: 'subject', type: 'text', wrapText: true },
    { label: 'Status', fieldName: 'status', type: 'text', initialWidth: 100 },
    { label: 'Resolution Status', fieldName: 'resolutionStatus', type: 'text', initialWidth: 160 },
    { label: 'Created', fieldName: 'createdDate', type: 'date', typeAttributes: DATE_TYPE_ATTRS, initialWidth: 110 }
];

const AUTOMATION_COLUMNS = [
    CASE_LINK_COLUMN,
    { label: 'Subject', fieldName: 'subject', type: 'text', wrapText: true },
    { label: 'automationEligibility', fieldName: 'automationEligibility', type: 'text', initialWidth: 150 },
    { label: 'Suggested Fix', fieldName: 'suggestedFix', type: 'text', wrapText: true }
];

const DEVELOPER_COLUMNS = [
    CASE_LINK_COLUMN,
    { label: 'Subject', fieldName: 'subject', type: 'text', wrapText: true },
    { label: 'resolutionStatus', fieldName: 'resolutionStatus', type: 'text', initialWidth: 150 },
    { label: 'nextStep', fieldName: 'nextStep', type: 'text', wrapText: true }
];

const SESSION_COLUMNS = [
    { label: 'Summary', fieldName: 'summary', type: 'text', wrapText: true },
    { label: 'Topic', fieldName: 'feature', type: 'text', initialWidth: 170 },
    { label: 'Case #', fieldName: 'caseNumber', type: 'text', initialWidth: 110 },
    { label: 'Logged', fieldName: 'createdDate', type: 'date', typeAttributes: DATETIME_TYPE_ATTRS, initialWidth: 170 }
];

const CARD_DEFS = [
    {
        key: 'agent',
        title: 'AI Support Agent',
        description: 'Conversations Testy logged with a summary',
        icon: 'standard:bot',
        dataKey: 'agentSessions',
        columns: SESSION_COLUMNS,
        emptyTitle: 'No activity recorded yet',
        emptyBody: 'Log_Conversation writes a summary here once Testy finishes a conversation. Talk to Testy in the chat widget to create the first entry.'
    },
    {
        key: 'cases',
        title: 'Case Management',
        description: 'Every case Testy created or tracked',
        icon: 'standard:case',
        dataKey: 'recentCases',
        columns: CASE_COLUMNS,
        searchable: true,
        emptyTitle: 'No cases found',
        emptyBody: 'No case number or subject matches that search. Try a different keyword or clear the search to see all cases.'
    },
    {
        key: 'automation',
        title: 'Automation',
        description: 'Diagnosed cases eligible for an automated fix',
        icon: 'utility:bolt',
        dataKey: 'automationCases',
        columns: AUTOMATION_COLUMNS,
        emptyTitle: 'No automation-eligible cases yet',
        emptyBody: 'Cases show up here once Testy Developer Support diagnoses one as "Safe to automate" or "Suggest only".'
    },
    {
        key: 'developer',
        title: 'Developer Support',
        description: 'Cases escalated for a human engineer',
        icon: 'utility:apex',
        dataKey: 'developerReviewCases',
        columns: DEVELOPER_COLUMNS,
        emptyTitle: 'No cases in developer review',
        emptyBody: 'Nothing is currently escalated. Cases land here when Testy Developer Support sets Resolution Status to "Developer Review".'
    }
];

export default class TestyOpsConsole extends LightningElement {
    selectedKey = null;
    searchTerm = '';
    wiredResult;
    dashboard;
    loadError;

    @wire(getDashboardData)
    wiredDashboard(result) {
        this.wiredResult = result;
        if (result.data) {
            this.dashboard = result.data;
            this.loadError = undefined;
        } else if (result.error) {
            this.loadError = result.error?.body?.message || 'Unknown error';
        }
    }

    get isLoading() {
        return !this.dashboard && !this.loadError;
    }

    get stats() {
        return (
            this.dashboard?.stats || {
                casesCreated: 0,
                routedToDeveloperSupport: 0,
                diagnosed: 0,
                resolved: 0,
                escalated: 0,
                diagnosedWithFix: 0,
                escalatedForReview: 0
            }
        );
    }

    get cards() {
        return CARD_DEFS.map((def) => {
            const rows = this.dashboard ? this.dashboard[def.dataKey] || [] : [];
            const isSelected = this.selectedKey === def.key;
            return {
                ...def,
                count: rows.length,
                articleClass: isSelected
                    ? 'slds-card slds-card_boundary testy-card testy-card_selected'
                    : 'slds-card slds-card_boundary testy-card'
            };
        });
    }

    get selectedCard() {
        return CARD_DEFS.find((def) => def.key === this.selectedKey);
    }

    get currentColumns() {
        return this.selectedCard ? this.selectedCard.columns : [];
    }

    get currentRows() {
        if (!this.selectedCard || !this.dashboard) {
            return [];
        }
        const rows = (this.dashboard[this.selectedCard.dataKey] || []).map((row) =>
            row.caseNumber && this.selectedCard.key !== 'agent' ? { ...row, caseUrl: `/lightning/r/Case/${row.id}/view` } : row
        );
        if (!this.selectedCard.searchable || !this.searchTerm) {
            return rows;
        }
        const term = this.searchTerm.toLowerCase();
        return rows.filter(
            (row) =>
                (row.caseNumber && row.caseNumber.toLowerCase().includes(term)) ||
                (row.subject && row.subject.toLowerCase().includes(term))
        );
    }

    get hasRows() {
        return this.currentRows.length > 0;
    }

    get isSearchActive() {
        return Boolean(this.selectedCard?.searchable && this.searchTerm);
    }

    get emptyTitle() {
        if (this.isSearchActive) {
            return 'No cases found';
        }
        return this.selectedCard ? this.selectedCard.emptyTitle : '';
    }

    get emptyBody() {
        if (this.isSearchActive) {
            return `No case number or subject matches "${this.searchTerm}". Try a different keyword or clear the search.`;
        }
        return this.selectedCard ? this.selectedCard.emptyBody : '';
    }

    handleCardClick(event) {
        const key = event.currentTarget.dataset.key;
        this.selectedKey = this.selectedKey === key ? null : key;
        this.searchTerm = '';
    }

    handleSearch(event) {
        this.searchTerm = event.target.value;
    }

    handleClearSearch() {
        this.searchTerm = '';
        const input = this.template.querySelector('lightning-input[data-id="case-search"]');
        if (input) {
            input.value = '';
        }
    }

    handleRefresh() {
        refreshApex(this.wiredResult);
    }
}