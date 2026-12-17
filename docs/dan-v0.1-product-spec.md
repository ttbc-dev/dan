# Dan v0.1 — Product Specification

Draft 0.6 / 2026-12-13

## 1. Background and Purpose

Autonomous software development requires not only executing development tasks but also deciding which work to start from a backlog. Dan provides work selection independently of development agents and orchestrators.

The predecessor, Devflow, began as an issue selector and expanded into plan publication, issue refinement, and pull request triage. OSS v0.1 concentrates on selection rather than attempting to port every existing capability.

## 2. Product Definition

Dan is a Work Selection Engine that identifies actionable issues from a backlog according to explicit development intent and configurable development rules, returning prioritized candidates with the rationale behind their selection.

Its primary consumer is the Taisan Selector, but Dan can also operate independently of Taisan. Executing development work, managing queues, retrying tasks, reviewing changes, and merging pull requests are outside its responsibilities.

## 3. Use Cases

- Advance a milestone by prioritizing its issues while retaining other eligible issues as candidates. Restrict the scope with a Filter only when necessary.
- Advance a milestone while addressing critical bugs or explicitly prioritized issues first.
- Fix bugs within an available time budget. Dan ranks bugs; the caller, such as Taisan, manages the time budget.
- Focus on stabilizing a particular component using relevant labels and other selection conditions.
- Inspect selected issues and reasons for non-selection through the CLI.
- Reproduce a previous selection from recorded inputs and effective configuration.

## 4. Responsibilities and Boundaries

| Component | Responsibility |
| --- | --- |
| Dan | Backlog observation, Readiness, Eligibility, dependency resolution, prioritization, and selection evidence |
| Taisan | Candidate acceptance, execution queues, execution authorization, concurrency, time budgets, and execution state |
| Coding-worker | Performing implementation, review, and corrective work |
| Tracker | Managing issues and providing facts |

Selection by Dan is not authorization to execute. The caller is responsible for handling state changes after selection, preventing duplicate execution, and revalidating conditions immediately before execution.

## 5. Domain Model

| Concept | Meaning |
| --- | --- |
| Work Item | A tracker issue represented with the attributes required for selection |
| Snapshot | Issues within the relevant scope, facts needed for dependency evaluation, observation time, and provenance |
| Repository Policy | Standing development rules, Readiness requirements, exclusions, and dependency extraction settings |
| Selection Policy | The Filter and Priority for a particular invocation, reusable through named Profiles |
| Dependency Graph | Extracted dependencies represented using common issue identities |
| Readiness Rule | Built-in or user-defined validation logic conforming to a common contract |
| Readiness Report | Per-rule results, reasons, evidence, and the aggregate outcome |
| Strategy | A replaceable approach to evaluation, extraction, or prioritization |
| Selection | An ordered set of selected issues, reasons for non-selection, and decision evidence |

In v0.1, one issue corresponds to one development unit. Grouping multiple issues is out of scope, and an extension mechanism solely for grouping is not required.

## 6. Core Capabilities

### 6.1 Readiness

Validate the organization's Definition of Ready. Separate the Readiness Engine from individual rules, and support Built-in Rules and Custom Rules through a common contract. Users can select rules, configure parameters and applicability conditions, and add custom rules for checks that built-in rules cannot express. Dan does not introduce its own rule-definition DSL.

#### Responsibilities of the Engine and Rules

The Engine validates configuration, evaluates applicability conditions, executes rules, aggregates results, and generates evidence. Each rule performs a specific check using a normalized issue and explicit inputs and configuration. Rules do not modify issues or the tracker, and cannot override Dependency, Availability, or Eligibility decisions.

| Result | Meaning |
| --- | --- |
| PASS | The applicable rule's requirements are satisfied |
| FAIL | The requirements are not satisfied |
| SKIP | The applicability condition does not match |
| UNKNOWN | Required inputs are missing, evaluation is inconclusive, or execution fails |

An issue is Ready only when every applicable mandatory rule returns PASS. Any FAIL yields Not Ready; if there is no FAIL but at least one UNKNOWN, the aggregate outcome is Unknown. Neither outcome is eligible for selection. SKIP is distinct from PASS. Unknown rules, invalid configuration, and rule loading failures must not be silently ignored. An inconclusive applicability condition must not be treated as SKIP. Record each rule's identity, version, effective configuration, result, reason, and supporting evidence.

#### Built-in Rules (Initial Candidates)

| Rule | Validation |
| --- | --- |
| `required_section` | Presence of a specified section |
| `non_empty_section` | Presence of content in a specified section |
| `required_label` | Presence of a specified label |
| `label_pattern` | Label naming conventions or namespaces |
| `pattern_match` | Format of the issue body or a section |
| `checklist_resolved` | Completion of a checklist |
| `decisions_resolved` | Recorded decisions and their rationale |

This is a candidate inventory, not an exhaustive rule set required for the first release. The predecessor Devflow's `Decisions required` check validates both checked items and the format of the chosen option and rationale. Preserve this approach as a built-in rule. Even when issue size or design quality cannot be evaluated directly, explicit size attributes or records of review and approval can be checked. The presence of such a record does not establish the correctness of the underlying judgment.

#### Custom Rules

Users must be able to add their own rules without modifying Dan Core. Built-in and custom rules conform to the same Rule Contract. The standard selection path does not depend on an LLM, and custom rules should primarily perform deterministic validation. External facts must be obtained and recorded as explicit inputs where needed. Evaluations relying on hidden I/O, clocks, or randomness must not be represented as reproducible. LLM-based semantic evaluation is an explicit option, not a mandatory capability or implicit fallback.

v0.1 includes a minimal working Custom Rule registration and execution mechanism, demonstrated with at least one user-defined rule. An external-process mechanism using a bounded, versioned JSON protocol is the current implementation candidate, subject to feasibility validation. The technical design will establish the extension mechanism, registration, permission boundaries, execution limits, failure handling, and reproducibility guarantees. A full plugin distribution and discovery ecosystem is not required for v0.1.

#### Illustrative Configuration

The following YAML illustrates rule selection, parameters, and applicability conditions. It is not a finalized configuration schema.

```yaml
readiness:
  rules:
    - type: builtin/required_section
      section: Acceptance Criteria
    - type: builtin/non_empty_section
      section: Objective
      when:
        label: type:feature
    - type: builtin/non_empty_section
      section: Steps to Reproduce
      when:
        label: type:bug
    - type: builtin/decisions_resolved
      section: Decisions required
      allow_missing: true
      require_rationale: true
    - type: custom/design-approved
      when:
        label: type:feature
```

A rule without `when` applies to every issue in scope. Consider sharing condition expressions with Filter and Priority. The custom rule name illustrates a user-provided implementation, not a standard rule shipped by Dan.

Structural conformance does not guarantee semantic completeness or successful implementation and review. Evaluate built-in rule coverage against real issue collections to identify missing rules and configuration options.

### 6.2 Eligibility

Determine whether an issue is within the selection scope according to standing exclusions and the current Filter. Label names and label requirements are not hard-coded. Selection Policy cannot override the safety conditions of Repository Policy.

### 6.3 Dependency Resolution / Availability

Readiness describes the preparation of the issue itself; Availability describes whether work can begin given observed state. These are independent judgments. Completing a dependency need not change the issue's Readiness.

#### Dependency Extraction

Repository Policy specifies how dependencies are represented, and the extraction mechanism is replaceable. GitHub-native dependencies and configurable Markdown sections are candidate standard mechanisms for v0.1. Normalize extraction results into a common Dependency Graph, retaining source and target identities, extraction evidence, and unknown or invalid references.

Readiness and extraction may inspect the same body section, but neither depends on the other's judgment. Readiness configuration determines whether a section is required. An absent optional section may mean no dependencies only when the extraction contract explicitly defines that meaning and the necessary observations are complete.

#### Dependency Resolution

Core owns resolution semantics rather than delegating them to extraction strategies. Observe issues outside the Filter when they are needed as dependency targets.

| Observed State | Dependency Outcome |
| --- | --- |
| All dependencies are complete, or absence of dependencies is confirmed | Resolved |
| An incomplete dependency exists | Blocked |
| An unresolved dependency cycle exists | Blocked |
| Dependency state is unknown, a reference is invalid, or extraction is inconclusive | Unknown |

Do not select Blocked or Unknown issues. Preserve multiple reasons when applicable. Technical design will define when tracker closure counts as completion, including cases such as `not planned`.

#### Availability

In addition to dependency resolution, evaluate issue state, in-flight information such as associated pull requests, and caller-supplied exclusions. An issue is Available only when all required conditions are established. Distinguish known blockers (Blocked) from missing necessary facts (Unknown). Distinguish an overall retrieval failure from a successful selection result.

Dan does not persist execution state. Taisan retains final responsibility for execution authorization and duplicate prevention.

#### Illustrative Configuration

The following examples express intent rather than a finalized schema.

```yaml
readiness:
  rules:
    - type: builtin/required_section
      section: Objective
    - type: builtin/required_section
      section: Acceptance Criteria
    - type: builtin/required_section
      section: Dependencies

dependencies:
  source: markdown-section
  section: Dependencies
```

An alternative using GitHub-native dependencies:

```yaml
dependencies:
  source: github-native
```

Technical design will establish reference syntax, missing-value semantics, and how multiple extraction sources are combined or reconciled.

### 6.4 Prioritization

Assign an order to actionable candidates. The standard mechanism is Ordered Rules: the first matching rule determines the priority tier. Section 7 defines the details. Selection order does not enforce execution order.

### 6.5 Selection

Combine the individual judgments and return qualifying issues in priority order. Distinguish out-of-scope issues, insufficient preparation, dependency blockers, and inconclusive evaluations. Distinguish a valid empty candidate set from a retrieval failure.

## 7. Selection Policy

Dan does not introduce a separate Focus concept for changing the direction of development. Separate standing Repository Policy from invocation-specific Selection Policy. Selection Policy consists of Filter and Priority.

### 7.1 Filter

Restrict the selection scope using attributes such as milestones, labels, and issue IDs. Without a Filter, consider all issues satisfying Repository Policy. Filtering must not narrow the observation scope required to resolve dependencies.

### 7.2 Priority — Ordered Rules

Rank actionable candidates without restricting their scope. v0.1 uses ordered rules rather than weighted scoring as its standard mechanism.

For example, normal milestone development may use this order:

1. Explicitly prioritized issues
2. Critical bugs
3. Issues in the target milestone
4. Other bugs
5. Other issues

The first matching rule determines the priority tier. An issue matching multiple rules is not selected multiple times. Unmatched candidates belong to the final tier. Within each tier, use explicit sort conditions and a stable tie-breaker. If no actionable candidates remain in higher tiers, select from lower tiers.

Priority cannot override Readiness, dependencies, or standing exclusions. Explicitly prioritized issue IDs obey the same constraints.

#### Illustrative Configuration

This YAML illustrates Ordered Rules without fixing syntax or key names. The first matching condition determines the tier; `order_by` specifies ordering within a tier.

```yaml
priority:
  rules:
    - issues: [658, 672]
    - label: severity:critical
    - milestone: v0.5
    - label: type:bug
  order_by:
    field: created_at
    direction: asc
```

Because no Filter is specified, issues outside the milestone remain candidates. Issue numbers illustrate a single-repository configuration; use scoped identities across repositories.

### 7.3 Selection Profile

Reuse named combinations of Filter and Priority. Users may define profiles such as `milestone`, `bug-fix`, and `balanced`. These are reusable configurations, not built-in development modes.

The caller specifies a Profile or selection conditions for the current invocation. Dan does not persist a mutable active Profile. Changes apply to subsequent selections and do not alter previously accepted work. Technical design will define configuration precedence and syntax.

#### Illustrative Profile Configuration

```yaml
selection_profiles:
  milestone:
    priority:
      rules:
        - label: severity:critical
        - milestone: v0.5
        - label: type:bug
  bug-fix:
    filter:
      labels: [type:bug]
    priority:
      rules:
        - label: severity:critical
        - label: severity:high
```

`milestone` illustrates prioritization; `bug-fix` illustrates scope restriction. Configuration syntax and defaults remain open.

### 7.4 Exceptional Work and Manual Dispatch

To prioritize a particular issue in the next automatic selection, specify its ID in Priority Rules. To submit work immediately, use Taisan's manual dispatch. The latter bypasses Dan selection and does not imply that Dan Readiness checks have passed. Taisan's acceptance and execution constraints still apply.

### 7.5 Balance and Future Extensions

Ordered Rules may starve lower tiers when higher-priority candidates are continuously available. v0.1 does not guarantee allocation ratios or fairness across work types. Consider Allocation, Fairness, Aging, or Weighted Scoring if operational needs justify them. Allocation guarantees across invocations require additional information such as history and are outside the initial scope.

## 8. Extensibility

Configuration changes parameters within an approach. A Strategy replaces the approach itself. An Adapter owns the boundary with an external system. Technical design determines concrete configuration formats and dynamic plugin mechanisms. Not every capability needs to become a Strategy. Readiness uses Built-in and Custom Rules with a common Rule Contract, while the Engine owns aggregation and safety conditions. Dependency extraction is replaceable, but Core guarantees graph analysis and dependency resolution safety conditions.

Adopt a GitHub-first approach. As in Taisan, isolate Core from external APIs through a minimal selection-oriented domain model and Adapter boundary. GitHub-specific authentication, retrieval, and pagination belong to the Adapter. Implementing other trackers is outside v0.1.

All mandatory capabilities operate without an LLM. LLM-based semantic evaluation is explicitly selected and never an implicit fallback. If introduced later, record the evaluation result, evidence, and evaluation method so selection can be reproduced using the recorded evaluation as input.

## 9. Decision Evidence and Invariants

Generate a Selection Record for every selection. A dedicated database is not required. Provide the record as a structured artifact that callers can retain.

The record includes:

- Selection scope; Snapshot identity, observation time, and content digest.
- Effective Repository Policy and Selection Policy, including Filter, Ordered Priority Rules, Profile name, and resolved configuration.
- Strategy identities, versions, effective configuration, and exclusions.
- Per-issue judgments and reasons.
- Per-rule identities, versions, effective configuration, applicability conditions, results, reasons, and evidence.
- Dependency extraction sources, evidence, and resolution outcomes; Availability evidence.
- Matching Priority Rule, priority tier, sort conditions, ranking rationale, selection order, and result digest.

Full reproduction requires the Snapshot itself and corresponding Strategy implementations; digests alone are insufficient. Provide a means to retain or reference the Snapshot. For externally executed rules, reproduction also depends on the recorded inputs and corresponding rule implementation; external behavior is not guaranteed deterministic by Core.

Invariants:

- Identical Snapshots, effective configuration, and Strategy versions produce identical semantic results for deterministic evaluation.
- Separate observational metadata such as timestamps from semantic result identity.
- Never promote unknown facts into affirmative judgments.
- Never return incomplete retrieval as a successful empty result.
- CLI and external Adapters use the same Core and do not implement independent selection rules.
- Tracker access is read-only. Do not include credentials in evidence or execute tracker text as instructions.

## 10. Taisan Integration

The existing Selector Protocol v1 uses `grouped_sources_v1`, which supports multiple sources per candidate. OSS v0.1 maps a single issue to a single candidate. The existing Adapter handles `selector_version`, `policy_revision`, source revision, content digest, and proposal key.

The `policy_revision` value alone does not explain effective configuration or selection order. Technical design will determine how to deliver Dan's Selection Record to the caller without conflicting with the existing protocol. Prioritize compatibility and do not assume changes to Taisan until their necessity is established.

## 11. v0.1 Scope

In scope: GitHub observation, Snapshots, deterministic Readiness (Engine, built-in rules, common Rule Contract, and minimal working Custom Rule execution), Eligibility, dependency extraction and resolution, Availability, prioritization, Filter, named Selection Profiles, explicit issue ID prioritization, Selection Records, CLI, and Taisan Selector Adapter.

The Custom Rule mechanism must be demonstrated in v0.1. Its concrete implementation is subject to technical design and feasibility validation.

Out of scope: a custom rule DSL, multi-issue grouping, automatic issue creation/refinement/splitting, Plan Publish, PR Triage, execution management, mandatory LLM evaluation, other tracker implementations, Weighted Scoring, Allocation/Fairness, Aging, and a full plugin distribution ecosystem. MCP is a candidate additional interface using the independent Core; whether it is mandatory for the first release remains undecided.

## 12. Success Criteria

- Switching Selection Profiles on the same backlog produces the expected different candidates and ordering.
- Milestone prioritization retains actionable issues outside the milestone and allows critical bugs or explicitly designated issues to rank first.
- Scope restriction by Filter, ranking by Priority, and fallback to lower tiers when higher candidates are blocked are independently testable.
- Explicit prioritization does not bypass Readiness, dependencies, or standing exclusions.
- Reference examples demonstrate different issue formats and label conventions without modifying Core.
- Conditional rules apply to different issue types; built-in and custom rules are evaluated through the same contract, including a working user-defined rule.
- Rule failure, inconclusive evaluation, and non-applicability are distinguished; mandatory FAIL or UNKNOWN never becomes Ready.
- Unprepared, dependency-blocked, or inconclusive issues are not selected.
- Different dependency representations produce equivalent graphs and use identical resolution semantics.
- A Ready issue with an incomplete dependency is not selected; once the dependency is complete, it can be selected if other conditions hold.
- Dependencies outside the Filter, cycles, invalid references, retrieval failures, and in-flight information can be tested distinctly.
- All mandatory use cases work without an LLM.
- Records explain selection reasons and effective configuration, and retained inputs enable reproduction.
- Contract tests and live integration demonstrate that Taisan accepts single-issue candidates.

## 13. Open Decisions

Strategy granularity; Filter condition expressions; precedence between Profiles and invocation-specific settings; default within-tier sorting and tie-breaking; configuration format; standard dependency extraction mechanisms; multiple extraction sources; completion semantics (`closed`, `not planned`, etc.); detailed in-flight detection; initial built-in rule inventory; rule applicability expressions; Custom Rule execution and registration mechanism, security and reproducibility contracts; cross-repository ranking; evidence delivery and retention; initial MCP support; implementation language and reuse of existing code.

## 14. Research Basis and Limitations

Earlier development automation experiments informed this specification, particularly deterministic selection, explicit decision records, policy configuration, and selector interoperability. The requirements in this document stand independently of those implementations.

- [Taisan architecture](https://github.com/ttbc-dev/taisan/blob/main/docs/architecture.md): GitHub-first approach, separation of Core and Host Adapter, and scoped opaque identities.

This document is a product specification, not a finalized technical contract. A comprehensive audit of implementations and callers, direct validation of Taisan's Selector schema, and test execution have not been performed as part of this specification. Concrete evidence formats and delivery mechanisms remain proposals.

Draft 0.3 separated dependency extraction from resolution and introduced illustrative Priority, Profile, and Dependency YAML. GitHub-native dependency retrieval and reuse of existing parsers remain uninvestigated. The YAML examples are implementation references, not compatibility guarantees.

Draft 0.4 established the Built-in Rules + Custom Rules approach and updated responsibilities, evidence, examples, and success criteria. Coverage of the initial built-in rule inventory remains unvalidated.

Draft 0.5 is the English edition of Draft 0.4 with the subsequent decision to include minimal working Custom Rule execution in v0.1. The external-process approach remains a hypothesis pending feasibility validation. Native MCP validation on Linux remains a separate technical readiness activity. Neither validation is represented here as completed. Compiler adoption and integrated regression validation remain technical readiness activities, separate from the product requirements.

Draft 0.6 adopts Dan as the product name. References to Devflow are retained only when describing the predecessor implementation. Product requirements are unchanged.
