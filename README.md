# Testy: Agentforce Service Agent

Testy is a customer support agent built on Salesforce Agentforce. Customers chat with it in English, Hindi or Hinglish, and it answers in the language they used. It verifies the customer by email code, then helps with orders, deliveries, reservations and support cases.

The project also contains a developer support pipeline. When a customer reports a problem, the pipeline investigates the case, searches the org's code for the likely cause, drafts a diagnosis with a Salesforce-hosted model, and groups repeated bugs into Problem records with a suggested root cause.

## Features

### Customer agent (Testy)

| Area | What the agent does |
|---|---|
| Customer verification | Sends a 6-digit code by email and checks it before any private data is shown. Codes expire after 10 minutes, with a resend cooldown and a limit on attempts. |
| Orders and deliveries | Finds orders, cancels orders and reschedules deliveries using the standard Service Agent flows. |
| Reservations | Shows available time slots and confirms reservations. |
| Cases | Creates a case from the conversation, adds comments and reports the status of existing cases. |
| Known issues | Checks open Problem records so customers hear about known issues straight away. |
| General questions | Answers from Salesforce Knowledge. |
| Conversation log | Saves a summary of each conversation for later review. |

### Developer support pipeline

| Step | Apex class |
|---|---|
| Collect case details and keywords | `InvestigateCaseService` |
| Search Apex, triggers and other code through the Tooling API | `DeveloperSupportCodeSearchAction` |
| Draft a diagnosis: root cause, suggested fix, confidence, evidence | `DeveloperSupportAiDiagnosis`, `DeveloperSupportAutoDiagnosisQueueable`, `DeveloperSupportDiagnosisFinalizer` |
| Save the diagnosis on the case | `DeveloperSupportCaseAction`, `DeveloperSupportLogAction` |
| Group similar bugs into Problem records | `BugPatternProblemDetector` |
| Draft a root cause for each Problem | `ProblemRootCauseAnalyzer` |

The diagnosis uses the Salesforce Models API (`aiplatform` namespace) through the Einstein Trust Layer. No external API keys are stored in the code.

### Lightning components

| Component | Purpose |
|---|---|
| `testyOpsConsole` | Operations dashboard: case pipeline, agent sessions and items waiting for developer review |
| `testyIssueResolutionHub` | Case page component that shows the technical diagnosis, affected components and case activity |
| `coralCloudAiPlatform` | Overview page that combines metrics, recent cases and agent sessions |

## Project structure

```
force-app/main/default/
  aiAuthoringBundles/Testy_40/   Testy agent definition (topics, instructions, actions)
  classes/                       Apex: agent actions, pipeline, controllers and tests
  lwc/                           Lightning Web Components
config/                          Scratch org definition
```

## Requirements

- An org with Agentforce and the Agentforce Service Agent template (`SvcCopilotTmpl__AgentforceServiceAgent`) enabled.
- Einstein generative AI enabled, for the Models API and prompt templates.
- Salesforce CLI (`sf`) and Node.js for local tooling.

This source folder contains the agent, the Apex classes and the Lightning components. The custom objects, fields, flows, prompt templates and the Named Credential they use are configured in the org and are not included here. Before deploying to a new org, create these first:

| Type | Items |
|---|---|
| Objects | `Problem`, `ProblemRelatedItem`, `CaseRelatedIssue` (standard objects that must be enabled), `ProblemAnalyzerLog__c`, `Verification_Code__c` |
| Case fields | Diagnosis and triage fields used by the pipeline, for example `Error_Type__c`, `Error_Message__c`, `Component__c`, `Severity__c`, `Automation_Eligibility__c` |
| Flow | `Log_Conversation` |
| Prompt template | `ProblemRootCauseDraft` |
| Named Credential | `Tooling_API_Self_Callout`, used by the code search to call the org's own Tooling API |

## Deploy

```
sf org login web --alias my-org
sf project deploy start --source-dir force-app --target-org my-org
sf apex run test --target-org my-org --test-level RunLocalTests --wait 10
```

Set `default_agent_user` in `Testy_40.agent` to the agent user of your own org before deploying the agent.

### Files skipped on deploy

Two Apex classes used by the automatic diagnosis step, `DeveloperSupportCaseViewController` and `DeveloperSupportLogFetchQueueable`, are not part of this repository yet. The files that depend on them are kept for reference and listed in `.forceignore`, so the rest of the project deploys cleanly:

- `DeveloperSupportAutoDiagnosisQueueable`
- `DeveloperSupportDiagnosisFinalizer`
- `CaseTriggerHandler`
- `testyIssueResolutionHub`

Without them, the pipeline still runs when the agent or a user calls the actions; only the automatic start on new cases is missing.

## Local tooling

```
npm install
npm run lint          # ESLint for Lightning components
npm run test:unit     # Jest tests for Lightning components
npm run prettier      # Format the source
```

## Credits

The resort experience part of the project (experiences, sessions, bookings, weather and social media posts, the `coralClouds*` and `experience*` components) builds on the Coral Cloud Resorts sample app published by Salesforce Trailhead. The Experience Cloud login and registration controllers are the standard classes Salesforce generates for a new site.

## License

MIT. See [LICENSE](LICENSE). Parts that come from the Salesforce sample app and the generated Experience Cloud classes remain under the terms of their original authors.
