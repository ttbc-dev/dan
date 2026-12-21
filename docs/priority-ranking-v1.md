# Priority and Ranking Contract v1

Status: **Frozen for v0.1 by the issue #11 PR** (technical-spec sections 6, 9,
D-10). This document fixes ordered priority evaluation and the deterministic
ranking grammar. It is pure Core (`Dan::Priority`): no network, process,
environment, clock or filesystem access.

## Inputs and boundary

`Dan::Priority.rank(issues:, max_candidates:, policy:)` ranks exactly the
candidate set it is given. Callers (the selection pipeline, a later issue)
pass only issues that passed eligibility, readiness, dependency and
availability gates:

- priority never evaluates a gate and never adds or removes a candidate
  because of one — an explicitly prioritized issue that failed a gate is
  simply not an input;
- pre-eliminated issues are not inputs, so they never need sort facts.

`policy` is the effective `Policy::PriorityPolicy` or `nil` (no priority
configuration: every candidate takes the default tier 0, default sort).
`max_candidates` is an Integer in 1..32 (the `dan.selection-record/v1`
limit); any other value is a caller contract violation (`ArgumentError`).

## Ordered rules — first definite match wins

`priority.rules` are evaluated in declared order against the structural
predicate AST (`Policy::Condition`, closed over the three Kleene outcomes
`:match`, `:no_match` and `:unknown`; any other outcome is a contract
violation and raises `ArgumentError`, never a silent no-match):

| Evaluation | Effect |
| --- | --- |
| `:match` | first definite match assigns the tier: tier = rule index, `rule_index` = rule index, `predicate_unknown` = false — unless an earlier predicate was UNKNOWN (see below) |
| `:no_match` | continue to the next rule |
| `:unknown` | never matches; continue, recording that a predicate was UNKNOWN |

- **Unmatched**: tier = `rules.length` (the final default tier),
  `rule_index` = null, `predicate_unknown` = false. With zero rules every
  candidate is in tier 0.
- **Unknown predicate (non-mandatory)**: a candidate whose evaluation
  encounters an UNKNOWN predicate before the decisive match — or matches no
  rule at all — takes the default tier with `predicate_unknown` = true and
  `rule_index` = null. This is the diagnostic/default-tier fallback and is
  record-compatible: the frozen `dan.selection-record/v1` forbids a
  `rule_index` together with `predicate_unknown`. A definite match at an
  earlier rule short-circuits evaluation, so later rules are never consulted
  for that candidate.
- **Unknown predicate (mandatory)**: a rule may declare
  `"mandatory": true` (optional boolean, default false, in
  `dan.config/v1 $defs/priorityRule`). An UNKNOWN evaluation of that rule's
  predicate is a top-level invocation failure:
  `failure.reason_code = "mandatory_predicate_unknown"`,
  `failure.rule_index` = the rule index, `failure.identity` = the candidate.
  The ranking returns `ordered` and `selected` empty while `evaluations`
  retain the per-issue evidence; no issue becomes ineligible — eligibility
  is unaffected by a priority failure.

## Sort grammar (frozen)

Within a tier, the configured `order_by` applies:

```json
{ "field": "created_at" | "identity", "direction": "asc" | "desc" }
```

- Absent `order_by` (or absent priority configuration) defaults to
  `created_at` ascending.
- The final tiebreaker is always the canonical scoped issue identity
  ascending: `(host, repository, issue)` compared by UTF-8 byte order.
- `direction` reverses only the configured field comparison; the identity
  tiebreaker stays ascending.
- `created_at` compares chronologically: the UTC `Z` timestamp's
  seconds-precision prefix, then the optional fraction padded to 9 digits —
  never a raw lexicographic compare across a missing fraction
  (`...00Z` precedes `...00.5Z`). The accepted form is the
  `dan.snapshot/v1` dateTime pattern (shape check: `YYYY-MM-DDTHH:MM:SS`,
  optional 1–9 digit fraction, `Z`); offsets and other forms are malformed.
  Calendar range validity (month 01–12, and so on) is the observation
  adapter's responsibility under the same snapshot schema, not re-validated
  here.
- **Missing sort fact**: when the sort field is `created_at`, every ranked
  candidate must have a present, well-formed `created_at`. A missing or
  malformed value fails the invocation top-level
  (`failure.reason_code = "missing_sort_fact"`, `failure.identity` = the
  candidate) — never an identity-ordering fallback, never the current time,
  never implicit iteration order.
- An unknown `order_by` field or direction is a caller contract violation
  (`ArgumentError`); `dan.config/v1` already rejects it at configuration
  validation.

## Ranking result

- `evaluations` — every ranked candidate's `Evaluation`
  (`identity`, `tier`, `rule_index`, `predicate_unknown`) in canonical
  identity order.
- `ordered` — the same evaluations in rank order: tier ascending, then the
  configured `order_by`, then identity ascending. The comparator is a total
  order (identities are unique), so the order is independent of input
  ordering and repeated runs are byte-identical.
- `selected` — `ordered.first(max_candidates)`: `max_candidates` caps only
  the returned selection; evaluations and `ordered` keep the full scope.
- `failure` — `nil`, or a `Failure(reason_code, rule_index, identity)`.
  When non-nil, `ordered` and `selected` are empty and the invocation must
  fail top-level. Rule failures (mandatory unknown predicate) take
  precedence over sort-fact failures; the reported failure is chosen
  deterministically (reason code, rule index, identity).

## Deliberate limitations (v0.1)

- No weighted scoring, allocation, fairness or aging (product spec §7.5).
- No clock read: freshness or aging based on the current time is out of
  scope.
- Priority evidence shape is the frozen `dan.selection-record/v1` priority
  object; no extra fields are added.
