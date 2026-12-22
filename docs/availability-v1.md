# Availability Contract v1

Status: **Frozen for v0.1 by the issue #10 PR** (technical-spec sections 6, 8,
10). This document fixes availability evaluation: open-state availability,
active PR / in-flight facts and scoped caller exclusions. It is pure Core
(`Dan::Availability`): no network, process, environment, clock or filesystem
access, and no access to any Taisan execution store.

## Public surface

`Dan::Availability.evaluate(issue, coverage:, exclusions: [], policy: nil)`
returns an `Assessment(result, reasons)`:

- `result` — `:available`, `:blocked` or `:unknown` (wire names `AVAILABLE`,
  `BLOCKED`, `UNKNOWN` via the frozen result algebra);
- `reasons` — frozen, deduplicated reason codes in canonical order (definite
  blockers first, then unknowns).

Inputs:

- `issue` — a `Domain::Issue` observation.
- `coverage` — the snapshot's declared aspect `Domain::Coverage`. Only
  `coverage.in_flight` is consulted; the issue's own missing facts are
  recorded as UNKNOWN through the issue fields (matching the frozen
  `dan.selection-record/v1` availability fold).
- `exclusions` — caller-supplied issue references (e.g. Taisan
  `excluded_sources`) as `Domain::IssueRef` values: scoped identity plus a
  nullable `display_number`.
- `policy` — the validated `AvailabilityPolicy` (`selectable_states`,
  v0.1 frozen to `[:open]`); `nil` means the default `[:open]`.

A wrong input type is a caller contract violation (`ArgumentError`); data
failures in the facts become reason codes, never raised errors and never
silent successes.

Input types (frozen): `issue.state` is a Symbol (`:open`, `:closed`); an
expected string state such as `"open"` does not match `selectable_states`
and fails closed to BLOCKED, never AVAILABLE. `issue.in_flight` is `nil` or
an Array of `InFlightFact` values, and `policy.selectable_states` is an
Array of Symbols; any other shape is a caller-contract `ArgumentError`,
never a `NoMethodError` or a silent success. `InFlightFact.state` is the
raw observed String (`"open"`, `"draft"`, `"closed"`, `"merged"`, or
`nil`).

`Dan::Availability.exclusion_match(issue, exclusions)` is the single source
of truth for exclusion matching: it returns `Match(by_identity, by_number)`
with `excluded?` = either match. The selection pipeline (issue #12) calls
`Availability.evaluate` per issue, which applies this helper internally to
derive the `caller_excluded_*` reasons. Record verification
(`Selection::Record.decode_record`) re-checks the same scoped-identity /
same-repository display-number predicate when it verifies that an excluded
issue was recorded BLOCKED.

## Caller exclusions

Caller exclusions always block, regardless of rank, priority, dependency or
readiness state:

- **by scoped opaque identity**: an exclusion whose `identity` equals the
  issue's identity (`reason: caller_excluded_identity`);
- **by display number**: an exclusion with a **non-null** `display_number`
  equal to the issue's display number **within the same scoped repository**
  (`reason: caller_excluded_display_number`).

Consequences (frozen):

- a display number in another repository never collides;
- a null exclusion `display_number` never matches by number (identity matching
  still applies);
- an issue with a null display number never matches by number;
- identity and number matches are independent checks — both reasons are
  recorded when both apply (possibly from different exclusions).

## In-flight facts

`issue.in_flight` is an array of `InFlightFact(kind, ref, state)` or `nil`
(unobserved):

| Observation | Outcome |
| --- | --- |
| any fact with state `open` or `draft` | BLOCKED (`active_in_flight`) |
| all facts `closed` or `merged` | no blocker |
| any fact with state `nil` or any other value | UNKNOWN (`in_flight_state_unknown`) |
| `in_flight` is `nil` (unobserved) | UNKNOWN (`in_flight_unobserved`) |
| `coverage.in_flight` is `incomplete` or `unknown` | UNKNOWN (`in_flight_coverage_incomplete`) |

An unknown or unobserved fact state is never treated as inactive, and
incomplete in-flight coverage never proves "no active work". Facts of every
`kind` are evaluated the same way (the kind is evidence, not a filter).

## Issue state

The issue's `state` must be one of the policy's `selectable_states`
(default `[:open]`):

| Observation | Outcome |
| --- | --- |
| `state` is `nil` | UNKNOWN (`issue_state_unobserved`) |
| `state` not in `selectable_states` (e.g. `closed`) | BLOCKED (`issue_state_not_selectable`) |
| `state` in `selectable_states` | no state blocker |

## Aggregate fold (frozen)

- Any definite blocker (exclusion, active in-flight fact, non-selectable
  state) yields **BLOCKED**.
- Otherwise any unknown (unknown/unobserved in-flight state, unobserved
  in-flight facts, incomplete in-flight coverage, unobserved issue state)
  yields **UNKNOWN**.
- Otherwise **AVAILABLE**.

Every independent reason is preserved — overlapping blockers produce
multiple reasons — and the reason array is ordered canonically:

```text
caller_excluded_identity
caller_excluded_display_number
active_in_flight
issue_state_not_selectable
in_flight_state_unknown
in_flight_unobserved
in_flight_coverage_incomplete
issue_state_unobserved
```

The result equals the frozen `Dan::Selection.availability_aggregate` fold
for the same inputs under the frozen `[:open]` policy — the only policy a
schema-valid `dan.config/v1` can produce (record emission is issue #12).
The record fold does not read `policy.selectable_states`; a hand-built
non-default policy is outside the validated contract, mirroring the
dependency fold's documented known limitation.

## Independence

Availability has no priority, dependency or readiness input: an active work
fact or caller exclusion blocks regardless of priority, labels, milestone or
any other gate outcome, and availability never evaluates those gates.
Reasons are preserved independently from dependency and readiness reasons in
the selection record.

## Deliberate limitations (v0.1)

- No Taisan execution-store access: Dan does not persist or inspect
  execution state; exclusions are explicit caller inputs.
- Only `coverage.in_flight` is consulted at the snapshot level; snapshot-wide
  issues coverage is the observation adapter's contract.
- `selectable_states` is frozen to `[:open]` by `dan.config/v1`.
