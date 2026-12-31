# Dan v0.1 — Technical Specification

Status: **Draft 0.1 — review required**  
Date: 2026-12-17  
Product contract: [Dan v0.1 Product Specification](dan-v0.1-product-spec.md)  
Feasibility gate: [aot_mcp M0-G — CONDITIONAL GO](https://github.com/ttbc-dev/aot_mcp/issues/8#issuecomment-7785174045)

## 1. Purpose and decision status

Dan is a deterministic, read-only **Work Selection Engine**. Its output is an ordered list of single-issue candidates plus explainable decisions; it neither authorizes work nor changes issues. This technical design implements the Product Spec without importing the predecessor Devflow's orchestration, planning or PR triage features.

**Baseline decision:** Write Dan in explicit Ruby compatible with the required CRuby 3.4.x/4.0.x/4.1.x matrix and the pinned Spinel compiler, using the same Core for every interface. Integrate `aot_mcp` (renamed from `ruby-mcp` on 2026-12-30) only through an optional MCP server adapter; its M0 verdict permits Dan development **now**, not an assumption that the library's M1–M4 API and distribution are complete. No mandatory selection behavior requires an LLM.

**Classification:** Statements marked **Contract** are proposed, testable v0.1 semantics. Statements marked **Gate** require implementation evidence before shipping. **Review point** identifies an assumption needing caller/host validation. This document becomes normative only after design review and PR merge.

## 2. System boundaries and dependency direction

```text
GitHub read API -> GitHubSourceAdapter -> Observation/Snapshot
                                           |
Config + named Profile -> PolicyResolver --+--> SelectionCore
Caller exclusions -------------------------+      | normalize + validate
                                                  | eligibility/readiness
                                                  | dependency + availability
                                                  | priority + rank
                                                  v
                                           SelectionRecord
                                           /      |       \
                                         CLI   Taisan     MCP (optional)
                                               wire      aot_mcp stdio
```

**Contract:**
- Core is pure over explicit immutable input values (snapshot, effective policy, caller exclusions, registered rule implementations). No GitHub calls, subprocesses, clocks, environment reads, LLMs or credentials occur inside the selection algorithm.
- External adapters collect facts and map them to versioned input types; all output surfaces call the **same** Core. CLI and MCP never reinterpret readiness or ranking.
- GitHubSourceAdapter is read-only and has no authority to mutate trackers, submit work or inspect Taisan's execution store.
- Taisan owns acceptance, deduplication, concurrency, freshness rechecks, execution budgets and queues; Dan returns a proposal, **not authorization**.
- Only one issue per selected candidate in v0.1. Do not add abstractions for grouping.

Candidate module boundaries (filenames and public Ruby APIs are not yet frozen):

```text
lib/dan/
  domain/       # IssueRef, Issue, Snapshot, DependencyEdge, decisions
  policy/       # strict config schema, merging and predicate evaluator
  readiness/    # engine, builtin rules, externally registered custom rule adapter
  dependency/   # extraction strategies + deterministic resolver
  availability/ # closed/in-flight/caller exclusion checks
  priority/     # ordered rules, stable sort
  selection/    # immutable pipeline and records
  adapters/     # github source, taisan selector, optional mcp
  cli/          # command dispatch and rendering
```

Favor explicit classes and tables, not `eval`, `method_missing`, reflection or dynamically generated classes/methods. Each module declares its allowed external dependencies.

## 3. Runtime, build and dependency policy

- **Contract:** One Ruby source implementation, developed/tested on CRuby and compiled with Spinel. Avoid runtime engine branches and unsupported metaprogramming.
- **Contract — Ruby version policy:** Minimum supported Ruby series is 3.4 (no 3.3 support commitment). Daily development uses CRuby 4.1.0. Required CRuby compatibility checks run on 3.4.x, 4.0.x and 4.1.x with exact patch versions recorded in the toolchain manifest and CI (`3.4.13`, `4.0.10`, `4.1.0`). Do not require 4.0-only or 4.1-only language/library features. Add future Ruby series to the matrix only after stable release and explicit validation (Ruby 4.1 validation: [docs/results/2026-12-30-ruby-4.1-verification.md](results/2026-12-30-ruby-4.1-verification.md)).
- **Contract — Spinel semantic oracle:** CRuby 4.1.0 with `--enable-frozen-string-literal`, separately from ordinary CRuby compatibility checks. The oracle is for language-level comparisons, not a substitute for cross-runtime application and protocol conformance. CRuby 4.0.10 remains in the ordinary compatibility matrix.
- **Initial compiler pin (from aot_mcp, then ruby-mcp, M0):** Spinel tag `2026.11.29`, commit `355f03cb3c2b2fa2ce345dce8986419a0e8b815d`. Keep the compiler and Ruby pins independently recorded in a machine-readable Dan toolchain manifest, with source/target metadata. Compiler upgrades require their own cross-runtime regression evidence.
- **Gate — version migration:** the M0 evidence used CRuby 3.3.6; preserve that historical evidence. The new Ruby baseline is a target, not an already-validated support claim. See [aot_mcp #31](https://github.com/ttbc-dev/aot_mcp/issues/31) for migration. Establish Dan's own required CRuby matrix and pinned native verification before release; the migration does not block Dan's Core development.
- **Known constraints:** avoid the documented R01 Set/Struct dispatch shape; do not use `Hash#inspect` for serialization (D01). R01/D01 are aot_mcp (then `ruby-mcp`) M0 verdict finding IDs (see References) — distinct from this document's D-xx decision register. Prefer `JSON.generate` and stable explicit types. These are disciplined workarounds, not broad assertions of Ruby library compatibility.
- **Gate:** Actual Dan GitHub HTTP/auth, YAML config parsing, process launch, hashing, file IO and native packaging paths have **not** been validated by the M0 spike. Exercise every such dependency in Dan-specific CRuby/native contract tests before committing it as production-supported. Do not assume common gems compile under Spinel.
- Keep external dependencies minimal and explicit; prefer stdlib where tested. Network, TLS and process-management feasibility must be separately established in Dan, including failure handling.
- Initial native targets: macOS arm64 and Linux x86-64; pin build environment and record artifact hash, dynamic-library policy and clean-runtime tests. Native means AOT-distributed, **not** automatically statically linked.
- While private, CI can use Blacksmith. When public, CI uses standard GitHub-hosted Actions, following TTBC policy.

## 4. Versioned input model and observations

**Contract:** Normalize all source facts into a typed, versioned `Snapshot` before selection. Proposed `dan.snapshot/v1` shape:

```json
{
  "schema": "dan.snapshot/v1",
  "observed_at": "2026-12-17T00:00:00Z",
  "source": {"adapter": "github", "version": "1"},
  "scope": [{"host": "github.com", "repository": "opaque-repo-id"}],
  "complete": true,
  "issues": [],
  "dependencies": [],
  "coverage": {"issues": "complete", "dependencies": "complete", "in_flight": "complete"}
}
```

This is **illustrative only**, not the final JSON schema. Before implementation, freeze required fields, types, identity grammar, source revisions, pagination coverage and limits in a companion JSON schema and fixtures.

- Identity is scoped and opaque: `(host, repository_id, issue_id)`; number, display title and URL are **not** identity. Retain revision and canonical `title\nbody` content digest for Taisan: every emitted proposal's source binding requires both non-null, so an issue whose revision or digest could not be observed cannot be proposed — record it as UNKNOWN in the `SelectionRecord` rather than silently dropping it (an uncompleted required read still fails the entire live selection per below).
- Capture title, body, labels, milestone, state/state reason, display number (metadata retained for Taisan exclusion matching, never identity), source revision, created/updated timestamps, dependency references, linked PR/in-flight facts, completeness flags and provenance. Never infer `false` or `[]` from a failed/partial API fetch.
- GitHubSourceAdapter must handle authentication failure, pagination, rate limiting, changed or deleted issues, secondary lookups and repository boundaries. Every required read either completes with explicit coverage or fails the **entire live selection** as `source_unavailable`/`authentication_failed`; don't return success with a truncated backlog.
- Dependencies may reference issues outside the Filter; fetch their target facts without broadening allowed repository scope. Cross-repository references require explicitly authorized repositories; where a Taisan request supplies `repositories`, that array (1–64) is the hard bound — Dan's authorization can only narrow it, never expand it. Unresolvable targets yield Unknown, never Resolved.
- Snapshot digest is over canonical semantic observation fields, not `observed_at` or network timing. Preserve the full normalized snapshot for faithful replay; a digest alone cannot reproduce selection.
- Source text is untrusted data: no prompt interpretation, shell evaluation or secret disclosure.

**Review point:** Confirm exact GitHub API for native issue dependencies and linked PR/in-flight states; avoid basing correctness on unsupported endpoints or heuristics.

## 5. Strict configuration and policy resolution

**Contract:** v0.1 configuration is YAML parsed as **data** via a bounded safe parser: no arbitrary objects, aliases invoking object construction, executable tags or implicit code loading. Require a versioned top-level schema (`dan.config/v1`), reject unknown keys, duplicate ambiguous declarations, incompatible types and invalid rule references before any candidate is returned. Verify the chosen safe YAML parser on Spinel (Gate). JSON is an acceptable equivalent encoding when needed.

- `repository_policy`: mandatory standing exclusions, readiness rule list and parameters, dependency strategies, availability policy, and allowed custom-rule registrations.
- `selection_profiles`: named reusable `filter` and `priority` only.
- Invocation may name **one** profile and explicitly override its Filter/Priority at the whole-field level. Effective precedence: repository policy (non-overridable) -> named profile -> explicitly provided invocation Filter/Priority. Absence means inherit; an explicit empty Filter is a whole-field override that replaces the profile's Filter entirely — a deliberate widening to repository-policy scope, recorded in field origins. Record origins of every resolved field.
- A Filter restricts candidate selection, **not** dependency observation. A Priority rule orders eligible candidates, **not** eligibility. Conditions use a small structural, typed predicate AST (`all`, `any`, `not`, exact label/milestone/issue comparison), **not** a general-purpose custom DSL/eval. Unknown condition inputs propagate Unknown and never match by default.
- Built-in and custom rules share the versioned Rule Contract; config references explicit `type` and version. Unknown or unresolvable rule definitions make policy invalid; not a SKIP.

A complete example with exact condition grammar and configuration schema must accompany the first implementation PR. The examples in the Product Spec are conceptual and not already-valid API commitments.

## 6. Selection algorithm and safety semantics

```text
validate snapshot coverage + effective config
  -> normalize identity and fact completeness
  -> eligibility (standing exclusions + filter)
  -> readiness (engine + mandatory rule outcomes)
  -> dependency extraction/graph resolution
  -> availability (issue status, PR/in-flight, caller exclusions)
  -> priority (first matching ordered rule)
  -> stable rank + bounded candidate response
  -> selection evidence / outcome
```

**Contract:** Evaluation must retain independent per-issue reasons, including across stages even if an earlier gate fails; permitted short-circuiting may reduce work but cannot silently drop required reasons — the per-stage outcomes and reason codes the `SelectionRecord` records for every evaluated issue, selected or not (§9). All stages use one explicit result algebra: `PASS`/`FAIL`/`UNKNOWN`/`SKIP` for rules; `ELIGIBLE`/`INELIGIBLE`/`UNKNOWN` for scope; `RESOLVED`/`BLOCKED`/`UNKNOWN` for dependencies; `AVAILABLE`/`BLOCKED`/`UNKNOWN` for availability.

An issue is selectable **only if** eligible, Ready (every applicable mandatory readiness rule PASS), dependencies Resolved, and Available. Failed or Unknown conditions never become PASS. SKIP means proved not applicable, not an implicit PASS. Two distinct empty-rule cases: a policy declaring no mandatory readiness rules is rejected at configuration validation unless it explicitly opts into an empty readiness policy; and an issue with zero applicable mandatory rules at runtime is Ready only under that same opt-in — otherwise its readiness is UNKNOWN (no mandatory check was established), never an implicit PASS.

Priorities are **first-match wins**, with unmatched candidates in a final default tier. An Unknown priority predicate never matches; preserve a diagnostic and place an otherwise selectable candidate in the default tier unless the configuration declares that predicate mandatory for a reliable order, in which case fail the selection invocation — a top-level failure that leaves candidate eligibility unaffected. This distinction is captured in evidence.

**Default deterministic tie-breaker:** `created_at` ascending, then canonical scoped issue identity ascending (UTF-8 byte comparison). The default requires complete `created_at` coverage over every issue that reaches ranking — the candidates to be ordered: a missing or incomplete sort fact within that set is a configuration/data error that fails the selection — never an identity-ordering fallback — and is **not** silently replaced by a nondeterministic ordering; issues eliminated before ranking do not require the fact. Do not use implicit iteration order or current time.

A live selection can validly return zero candidates only with successful required observation and validation. Input/configuration failure is a distinct top-level error. In replay mode, apply the exact stored snapshot and policy without silently refreshing.

## 7. Readiness rule engine

**Contract:** Every rule receives normalized issue facts, explicitly provided auxiliary facts and validated rule configuration; returns:

```json
{
  "rule_id": "builtin/required_section",
  "rule_version": 1,
  "result": "PASS",
  "reason_code": "section_present",
  "evidence": {"section": "Acceptance Criteria"}
}
```

Illustrative only: freeze an actual JSON schema and bounded evidence format. The engine evaluates applicability separately from the rule and records PASS, FAIL, SKIP, UNKNOWN. The aggregate covers applicable **mandatory** rules — in v0.1 every configured readiness rule is mandatory, and a later non-mandatory/advisory marking would contribute evidence only, never changing the aggregate: a definite FAIL wins aggregate `NOT_READY`; otherwise UNKNOWN wins `UNKNOWN`; otherwise all applicable mandatory rules passing yields `READY`. Applicability Unknown is **UNKNOWN**, not SKIP. Rule exceptions, malformed results, expired deadlines and absent declared inputs are UNKNOWN (and recorded), never PASS.

Start with `required_section`, `non_empty_section`, `required_label`, `checklist_resolved`, and `decisions_resolved`; other Product Spec candidate rules can follow. The `decisions_resolved` rule validates the chosen option **and** recorded rationale, not merely a checked box. No built-in claims semantic correctness based on text format or approval marker alone.

### 7.1 Custom rules — separate process, bounded JSON

**Decision proposal:** In v0.1 run user-defined custom rules as an explicit argv-based **external process** using one request/one response JSON protocol, version `dan.rule/v1`. This keeps arbitrary custom code out of native Dan Core and allows users to implement rules with their own runtime (Ruby, Python, executable, etc.). It is **not** a security sandbox.

- Registration maps a stable rule ID/version to an explicit executable argv and declared input requirements. No shell invocation, dynamic Ruby code loading or searching PATH implicitly.
- Send only the normalized issue projection and declared facts/config, not credentials or unrelated issues; stdin/stdout bounded by explicit limits. Validate UTF-8, JSON schema and result identity. stderr is diagnostics only; redact secrets.
- Hard limits are implementation gates: request/output bytes, process runtime, stdout/stderr caps and concurrency. Abort and clean up process groups where supported. A nonzero exit, timeout, malformed result or unverified cleanup produces rule UNKNOWN. Never silently execute a fallback.
- Record executable identity/version, argv digest, rule config, input digest, response and observation metadata. Reproduction reuses retained external rule results by default; rerunning external code is a **new evaluation**, not guaranteed deterministic replay.
- Rule subprocess environment is an explicit allowlist, not inheritance: spawn with a cleared environment plus declared non-credential variables only — no inherited GitHub read or write token, Taisan authority, or other Dan-held secrets. Explicitly document that a local user-authored executable still inherits ordinary OS permissions unless isolated by an external sandbox.
- **Gate:** Validate Spinel native binary spawn, pipes, deadline and process-group handling on both target OSs. If that fails, keep the custom-rule process in a separate outer host adapter using the **same** versioned protocol; do not downgrade the v0.1 custom-rule requirement or create an unnoticed CRuby-only Core.

## 8. Dependency graph and Availability

**Contract:** Extraction strategies map GitHub-native dependencies and/or a configured Markdown section into normalized edges with source identity, target identity, source provenance and completeness. Core, not the extraction adapter, resolves graph semantics.

- An explicitly optional dependency section absent from a **complete** observation may yield an empty edge set. Missing or unparsed required data yields Unknown. Conflicting sources and malformed references remain evidenced and cannot silently disappear.
- A dependent issue is `BLOCKED` when any known incomplete prerequisite exists; a strongly connected cyclic prerequisite subgraph among unresolved members is `BLOCKED` — a cycle whose members are all complete blocks nothing. An invalid target, missing state or incomplete extraction is `UNKNOWN`, potentially accompanied by other known blockers. Only all known complete and fully observed dependencies yields `RESOLVED`.
- Treat GitHub `closed` with completion reason as complete only if configured and demonstrably mapped. Default: `closed/completed` counts as complete; `closed/not_planned` and `closed/duplicate` are not proof of completion and block dependents. Unknown closure reason is Unknown. Distinguish closed-ineligible from completed.
- Availability requires an open/selectable issue, no proven associated active PR/work and no caller exclusion. Known active PR/in-flight is BLOCKED; missing necessary in-flight coverage is UNKNOWN. Taisan `excluded_sources` always block, regardless of rank — matched per protocol by scoped issue identity, or by a matching non-null `display_number` within the same scoped repository.
- Any cross-repository dependency target outside authorized scope remains Unknown. Do not fetch unauthorized repositories opportunistically.

**Review point:** Confirm that Taisan-supplied exclusions and GitHub PR association coverage are sufficient to identify active work without overclaiming completeness.

## 9. Priority, selection and evidence

**Contract:** `priority.rules` are evaluated in declared order. First definite match assigns tier index; no match assigns last tier. Within tier, stable configured sort applies, then scoped identity as final tiebreaker. Filter, readiness and availability always precede ranking. `max_candidates` caps the *returned* candidates, not observation or evaluation scope.

Each selection emits a versioned `SelectionRecord` with:
- semantic snapshot digest and retained snapshot reference (or inline payload), observed scope/coverage, and effective policy with source origins and digest;
- Core/rule/strategy/version identifiers, rule inputs/outputs, applicability and reason codes, dependency graph and known/unknown evidence, availability and exclusion reasons;
- all evaluated candidate outcomes (including unselected reasons), rank tier and first matching rule, stable order, limits, selection digest;
- separate operational envelope for timestamps, GitHub request IDs, duration and environment fingerprint.

Canonical semantic digests exclude observation timestamps, volatile API pagination timings and rendered English diagnostic text; use canonical UTF-8 JSON with sorted object keys and deterministic arrays. Define the exact canonicalization independently of `Hash#inspect`, and test CRuby/native byte parity. Reproduction requires retained source facts, effective configuration and implementations; a digest by itself is not a replay artifact. Do not embed secrets or full credentials.

`SelectionRecord` is available as CLI JSON output and, where feasible, optional sidecar artifact path configured by the caller. The Taisan wire response must **not** add unsupported evidence fields.

## 10. CLI and Taisan adapter

**CLI proposal:** `dan select --repo OWNER/NAME --profile NAME --format json`, `dan explain --issue OWNER/NAME#N --snapshot PATH`, `dan replay --snapshot PATH --policy PATH`, `dan validate-config --config PATH`. `select` may repeat `--repo` up to the same 1–64 unique scoped repositories the Taisan request bounds, so one invocation can select across the full authorized multi-repository scope through the same Core. This is an interface draft; freeze argument grammar and exit codes in a CLI fixture/test before publishing. Distinguish valid-empty (success), config invalid, source unavailable, rule evaluation unknown, and incompatible protocol. Machine stdout is strictly structured output; diagnostics to stderr. Display-number issue addressing (`OWNER/NAME#N`) resolves through the source adapter to the scoped identity within authorized scope and fails closed when ambiguous or unresolvable; a retained snapshot is explained by its stored identities, including the captured display number.

**Taisan Selector Protocol v1:** The adapter launches through direct argv, reads exactly one bounded JSON request through EOF, returns exactly one validated JSON response through EOF, and uses the existing `grouped_sources_v1` capability with **one** source per proposal. No MCP wire protocol is involved in this path. Follow Taisan's [normative selector protocol](https://github.com/ttbc-dev/taisan/blob/main/docs/selector-protocol.md) and [schema](https://github.com/ttbc-dev/taisan/blob/main/docs/selector-protocol.schema.json); do not redefine or loosen its boundaries.

- `deadline_unix_ms` bounds the whole invocation: an absolute Unix-millisecond deadline at most 300,000 ms after the launcher's request construction. The launcher enforces it with a monotonic timer and terminates the process on expiry, producing a launcher-local bounded diagnostic whose vocabulary is defined by the launcher's run contract, not the wire protocol; `deadline_exceeded` is instead the adapter-emitted wire failure code for a deadline already expired or reached during selection. The adapter owns budgeting inside that bound — every required source read and rule evaluation must fit the remaining deadline; when it cannot, fail the invocation with a bounded error rather than returning a truncated observation or a partial response. Per-rule process limits (§7.1) nest inside this end-to-end budget.
- Populate response fields by provenance class, not one echo rule: echo request-bound fields exactly (selector/selector_version, policy_revision, and the exact `request_id` correlation); emit adapter-observed facts per source — the scoped issue identity including its required nullable `display_number` (captured per §4), the exact source `revision`, and the canonical `s1-issue-v1` `content_digest`; declare `required_permissions` sorted-distinct and equal to the request's permission set (provenance, not a grant); and compute the canonical `proposal-v1` key, which the launcher recomputes rather than trusts.
- Construct task fields per protocol: the adapter supplies `task.intent` — the request carries no intent field — as one explicit intent for the whole Work, 1–16,384 bytes with at least one non-whitespace character and no Unicode control characters U+0000–U+001F or U+007F–U+009F (the protocol's wire-string rule applies to every emitted string), propagated verbatim into the submit command; freeze its deterministic derivation from the candidate's normalized facts before implementation. `task.constraints` are sorted distinct and must include every request `task_constraints` entry. `task.verification_argv` must equal the request's ordered argv exactly; `task.verification_writable_paths` and `task.additional_verification_argv` are emitted only when the request declares them and must then equal the request exactly (a non-empty `additional_verification_argv` requires a non-empty primary `verification_argv`; writable paths must be normalized relative in-tree paths with no duplicates or ancestor/descendant nesting). Populate the required `provenance` object (`snapshot_cursor`, `fetched_unix_seconds`; each explicitly `null` when absent).
- The adapter must reject malformed request data, unrecognized versions or caps, oversize input/output, and invalid default task fields, and fail with `invalid_request` when it cannot resolve the request's `policy_revision` — the request carries the revision bound to the adapter's selection policy and task defaults, never a policy body, so an unresolvable revision is a request the adapter cannot honor rather than an internal fault. Never emit a partially valid response. Taisan validates **whole response** before submission and rechecks freshness/ownership.
- `max_candidates` is at most 32 per Taisan v1; candidate order is preserved. If the complete Dan record is too large for wire bounds, store it as a caller-configured **sidecar** with a verifiable digest/identity; do not smuggle fields into Taisan's strict response.
- **Review point:** Validate Taisan current deployed request/response conformance, exact issue ID mapping, revision/digest calculation, and policy_revision bump mechanics with fixture-level tests. A protocol schema match is necessary but not sufficient.
- **Gate:** Spawn an actual Dan binary through Taisan's selector launcher; verify zero admission on malformed results and correct candidate mapping for valid singletons.

## 11. Optional MCP interface (aot_mcp)

Dan's **mandatory** v0.1 surfaces are CLI and Taisan selector; MCP is an optional interface added once `aot_mcp` M1–M2 stabilizes. Maintain a `SelectionService` contract independent of MCP tool registration. This is compatible with Product Spec §11, which leaves initial MCP inclusion open.

- Use `aot_mcp` (renamed from `ruby-mcp`) as a library; do not bundle the experimental M0 echo slice as a production API or clone its implementation.
- Protocol revision `2025-11-25`, stdio transport initially; advertise only implemented tools. Keep output/data framing independent of CLI diagnostics (stdout must remain clean MCP).
- Proposed tools: `dan.select`, `dan.explain`, `dan.validate_config` (tool names/JSON schemas subject to M2 API verification). Tools are read-only; do not expose credentials or raw private snapshots by default.
- Prove consumer-defined tool registration and calls from a separate **Dan** entry point under CRuby and pinned Spinel, with official SDK interoperability and artifact-bound clean-runtime smoke on both target platforms.
- MCP library changes cannot alter the selection Core's rules. MCP integration failure cannot compromise CLI/Taisan availability.

## 12. Testing, evidence gates and milestone order

1. **Architecture/config foundation:** source fixture loader; normalized identity; strict config + profile tests; deterministic Core APIs with no network; establish the Ruby 3.4.x/4.0.x/4.1.x check matrix and recorded development/oracle pins.
2. **Readiness/eligibility:** builtin and custom-rule contract tests, mandatory fail/unknown/skip cases, override safety, test runtime parity.
3. **Dependencies/availability:** cycles, stale/invalid references, not-planned and duplicate closures, out-of-filter targets, partial fetch, in-flight and exclusions.
4. **Ranking/evidence:** ordered-rule first-match, lower-tier fallback, tie stability, canonical record digest, replay on retained snapshots.
5. **Live GitHub + CLI:** read-only authenticated pagination, API failures, deterministic fixture parity and rate-limit behavior.
6. **Taisan contract:** schema + semantic + adversarial tests, source digest and proposal-key vectors, real launcher integration.
7. **Custom-process/native release gate:** bound enforcement, crashed/slow/malformed rule adapters, native subprocess viability; packaging on macOS arm64 and Linux x86-64. Keep exact artifact SHA256 per test leg.
8. **Optional MCP consumer gate:** after aot_mcp M1/M2: initialization, list, call, schema errors and clean stdio on both runtimes; do not mark untested surfaces PASS.

For every gate record command, pin, OS/arch, test vectors, observed result, log, artifact hash and independent review state. No generic M0 feasibility spike is required again; **Dan-specific** integration tests are required. A non-run check is NOT RUN, never PASS.

## 13. Decision register and unresolved validation

| ID | Proposed decision | Required closure evidence |
| --- | --- | --- |
| D-01 | Spinel + CRuby single Ruby Core, fixed toolchain pin | Dan native capability matrix, CRuby 3.4.x/4.0.x/4.1.x compatibility, flagged 4.1.0 semantic oracle and runtime parity |
| D-02 | MCP outside Core, optional v0.1 | Dan consumer integration after aot_mcp M2 |
| D-03 | External-process custom rules with bounded JSON | Spawn/bounds/cleanup verification, fallback host boundary |
| D-04 | YAML safe-data config, versioned structural predicates | Spinel parser gate, schema fixtures |
| D-05 | GitHub native + Markdown dependency extractors | Actual API coverage, reconciliation tests |
| D-06 | closed/completed only is completed by default | GitHub state mapping and graph examples |
| D-07 | Explicit completeness, unknown never promotes | Partial fetch/adversarial test matrix |
| D-08 | Exact Taisan protocol v1, singleton proposals | Official schema plus launcher/admission E2E |
| D-09 | Stable semantic digests, full snapshot replay | CRuby/native golden vectors |
| D-10 | Deterministic priority and tie-breaking | Repeated runs/permutation invariance |

**Design review required before implementation:** resolve all Contract ambiguities against the Product Spec, identify blocked native APIs, confirm caller wire mappings, then split implementation into independently verifiable Issues. The draft does **not** claim production-ready aot_mcp, GitHub-native dependencies, or arbitrary native subprocess support.

## References

- [Dan Product Spec](dan-v0.1-product-spec.md)
- [aot_mcp #8 accepted M0 CONDITIONAL GO](https://github.com/ttbc-dev/aot_mcp/issues/8#issuecomment-7785174045)
- [aot_mcp roadmap](https://github.com/ttbc-dev/aot_mcp/blob/main/docs/roadmap.md)
- [aot_mcp M0 vertical slice](https://github.com/ttbc-dev/aot_mcp/blob/main/docs/results/2026-12-15-vertical-slice.md)
- [aot_mcp M0 cross-platform](https://github.com/ttbc-dev/aot_mcp/blob/main/docs/results/2026-12-15-cross-platform.md)
- [Taisan Selector Protocol v1](https://github.com/ttbc-dev/taisan/blob/main/docs/selector-protocol.md)
