# Selection Service Contract v1

Status: **Frozen for v0.1 by the issue #12 PR** (technical-spec sections 2, 6,
9; D-07/D-09). This document fixes the pure selection pipeline and the
record/replay contract. `Dan::Selection::Service` performs no network,
process, environment, clock or filesystem access: operational metadata is
caller-supplied and external rules run only through the injected
`rule_host` (`Dan::Adapters::RuleHost`, issue #15).

## Public surface

- `Dan::Selection::Service.run(snapshot:, config:, max_candidates:, profile:
  nil, filter: UNSET, priority: UNSET, exclusions: [], rule_host: nil,
  facts_by_issue: {}, operational: nil, policy_revision: nil, snapshot_ref:
  nil, retain_snapshot: true)` → `Result(record, failure)`.
- `Dan::Selection::Service.replay(record, facts_by_issue: {})` →
  `Result(record, failure)`.

Inputs:

- `snapshot` — a validated `Domain::Snapshot` (`dan.snapshot/v1`).
- `config` — a `dan.config/v1` document; validated through
  `Policy::Loader.config` (invalid config raises `Schema::Error`).
- `profile`, `filter`, `priority` — the invocation's profile name and
  whole-field overrides resolved by `Policy::Resolver` (origins recorded).
- `exclusions` — caller-supplied `Domain::IssueRef` values (Taisan
  `excluded_sources`, up to the protocol's 4096 bound retained by the
  record schema); must be unique by scoped identity and inside the
  snapshot scope (else `Schema::Error`), canonically sorted in the record.
- `max_candidates` — Integer 1..32.
- `rule_host` — external custom-rule host (`#observe(request)`); `nil` makes
  custom rules UNKNOWN, never PASS.
- `facts_by_issue` — `Domain::IssueIdentity` → facts Hash for declared
  custom-rule inputs (not retained in the record; see Replay).
- `operational` — caller-supplied operational envelope keys only
  (`started_at`, `finished_at`, `duration_ms`, `request_ids`,
  `environment`); unknown keys raise `ArgumentError`.
- `policy_revision` — optional opaque policy revision id retained in the
  record; `snapshot_ref` — optional retained snapshot reference.
- `retain_snapshot` — default true (inline snapshot payload retained for
  faithful replay); false requires a non-nil `snapshot_ref`.

## Pipeline (frozen)

For every observed issue, in canonical identity order (host, repository,
issue UTF-8 bytes), all stages are evaluated independently — an earlier gate
never drops later evidence:

1. **scope** — `Eligibility.evaluate` (standing exclusions + Filter).
2. **readiness** — `Readiness::Engine.evaluate` with the policy rules,
   custom-rule registrations, per-issue facts and the injected rule host;
   every rule's applicability, result, reason code, evidence, config and
   external execution metadata is retained.
3. **dependency** — `Dependency::Resolver.resolve_all` over a single
   shared context (completion reasons, cycles, blockers, unknown
   evidence).
4. **availability** — `Availability.evaluate` (caller exclusions,
   in-flight facts, issue state).
5. **selection gates** — an issue is *selectable* only when scope is
   `ELIGIBLE`, readiness is `READY`, dependency is `RESOLVED`, availability
   is `AVAILABLE` and the source binding is observed (`revision` and
   `content_digest` non-null — an unbound issue is recorded with
   `selected: false`, never proposed).
6. **priority** — `Priority.rank` over the selectable set only; an explicit
   priority rule can never bypass a gate because gated-out issues are not
   inputs. A ranking failure (`mandatory_predicate_unknown`,
   `missing_sort_fact`) is a top-level invocation failure: `Result` carries
   a `Failure` with `{rule_index}` / `{identity}` detail and **no record**;
   eligibility is unaffected.
7. **candidates** — the first `max_candidates` of the rank order, marked
   `selected: true`; selectable issues beyond the limit keep their priority
   evidence with `selected: false`.

The record's `evaluations` array lists the selected evaluations first in
candidate rank order, then the non-selected evaluations in canonical
identity order — matching the frozen record verification (candidates are
the selected evaluations in order) while staying deterministic.

## Failure semantics (frozen)

| Situation | Result |
| --- | --- |
| invalid snapshot/config/profile/exclusions/operational/limits types | raise `Schema::Error` / `ArgumentError` |
| non-default `completed_state_reasons` | raise `Schema::Error` (the frozen record verification fold assumes `["completed"]`) |
| incomplete snapshot coverage | `Failure(reason_code: "incomplete_observation", detail: {coverage})`, no record |
| priority mandatory unknown predicate | `Failure("mandatory_predicate_unknown", {rule_index, identity})`, no record |
| missing/malformed sort fact among ranked candidates | `Failure("missing_sort_fact", {identity})`, no record |
| valid empty snapshot (zero issues, complete coverage) | success record with zero evaluations and zero candidates |

A valid empty selection is a success record; every failure above is
distinct from it.

## Record and digest (frozen)

The emitted `dan.selection-record/v1` record is validated against the
schema before returning. Its semantic digest is
`Schema::CanonicalJson.digest("dan.selection-record/v1:", semantic_h)` and
excludes:

- the `digest` field itself;
- the `operational` envelope (timestamps, request ids, duration,
  environment — caller-supplied, never read from a clock);
- the embedded snapshot payload bytes (bound semantically through
  `snapshot.digest`, which itself excludes `observed_at`).

Retained replay inputs stay in the semantic document: snapshot digest,
effective policy document and digest, exclusions, strategies, per-rule
config/external metadata, all stage outcomes, candidates, limits.

`policy.effective` retains the validated `dan.config/v1` document, the
resolved profile, resolved filter and priority (wire form, including the
`mandatory` flags) and field origins; `policy.digest` is the canonical
digest of that document under `dan.effective-policy/v1:`.
`strategies` lists the configured dependency extraction strategies
(`dependency-github-native`, `dependency-markdown-section`) with version 1
and their effective configuration.

Determinism: identical semantic inputs yield identical semantic bytes and
digest; metadata-only changes (operational fields, snapshot `observed_at`)
do not change the digest; exclusions and the facts map are order-independent
sets. The snapshot document's own array order is semantic bytes bound by
`snapshot.digest`.

## Replay (frozen)

`Service.replay(record, facts_by_issue: {})`:

- requires the retained inline snapshot payload (ref-only records raise
  `ArgumentError`);
- checks the retained record's component shapes — bindings and the deep
  fields replay dereferences — before use; malformed retained data
  raises `Schema::Error`, never `NoMethodError`/`TypeError`;
- decodes the retained snapshot payload through the same loader
  contract a live snapshot satisfies (`dan.snapshot/v1` plus
  scoped-identity uniqueness, observed-edge endpoints and coverage
  agreement) and replays on the decoded values — a payload that merely
  projects a valid document fails closed;
- verifies the retained record's own integrity before recomputing: the
  stored digest must bind the record's semantic content
  (`record.compute_digest == record.digest`), otherwise
  `replay_mismatch` (no recomputed record is attached — none was
  computed); a record that cannot canonicalize is malformed and raises
  `Schema::Error`;
- re-applies the live-run exclusions contract to the retained
  exclusions (scope membership and duplicate scoped identity —
  violations raise `Schema::Error`) and keeps them as service-owned
  refs;
- validates and reconstructs the effective policy from the retained document
  with the same contracts as a live run: the config through `dan.config/v1`,
  the filter against the condition schema, the priority against the priority
  schema, and the origins against the frozen origin vocabulary plus the
  resolution contract — an `invocation` origin carries a non-null field, a
  `profile` origin carries the named profile's own field, a `default`
  origin carries none and the named profile carries no such field, and
  `repository_policy` is never an origin for
  filter/priority (a malformed retained effective policy raises
  `Schema::Error`);
- validates `facts_by_issue` exactly like `run` (IssueIdentity keys and Hash
  values; an invalid map raises `ArgumentError`, never a silent drift);
- reuses **retained external-rule results** through an internal replay host
  matched by the engine-issued `request_id` — it never spawns a process; a
  missing retained observation becomes UNKNOWN through the Engine;
  the request id binds the full `dan.rule/v1` request (rule, issue
  projection, declared-input facts and config), so an observation retained
  without external metadata, or whose external `response` is opaque
  metadata without a matching engine-issued `request_id`, cannot be
  verified against the replay request and fails closed with a nil response
  (UNKNOWN) surfacing as `replay_mismatch` — an unbound retained outcome
  is never guessed or re-served;
- recomputes the record and requires the semantic digest to equal the
  retained digest; otherwise returns
  `Failure(reason_code: "replay_mismatch", detail: {expected_digest,
  actual_digest})` with the recomputed record attached.

`facts_by_issue` must reproduce the original invocation's facts so that
custom-rule request ids match; facts are not retained inside the frozen
record schema. Re-running external code is explicitly a new evaluation
(`run` with a rule host), not replay.

## Known limitations (v0.1)

- Non-default `completed_state_reasons` are rejected fail-closed until the
  frozen record verification fold honors the policy (follow-up from issue
  #9).
- The effective policy document is retained as `boundedJson` (16 KiB /
  scalar 1024 chars); a configuration exceeding those record bounds is
  rejected by record schema validation, never truncated.
- Facts for custom rules are invocation inputs, not record fields; replay
  reproduces the same `request_id` only when the caller supplies the same
  `facts_by_issue`.
- Custom-rule observations retained without external metadata, or with
  external metadata whose `response` does not echo the request-bound
  `request_id`, are not replayable and fail closed with `replay_mismatch`.

## Fixtures

`test/fixtures/selection/backlog.json` and `config.json` — an end-to-end
backlog (ready, unready, blocked, excluded, in-flight, closed-dependency and
out-of-milestone issues) with `milestone`, `bug-fix` and `open-ended`
profiles exercising the product success criteria.
