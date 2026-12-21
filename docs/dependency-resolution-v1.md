# Dependency Resolution Contract v1

Status: **Frozen for v0.1 by the issue #9 PR** (technical-spec section 8,
D-06/D-07). This document fixes graph resolution semantics over a normalized
`dan.snapshot/v1`. Extraction (issue #8, `docs/dependency-extraction-v1.md`)
produces the edges; **Core owns resolution** here. It is pure
(`Dan::Dependency::Resolver`): no network, process, environment, clock or
filesystem access.

## Public surface

- `Dan::Dependency::Resolver.resolve_all(snapshot, policy = nil)` — frozen
  Hash of observed issue identity -> `Outcome`, covering every observed
  issue.
- `Dan::Dependency::Resolver.resolve(identity, snapshot, policy = nil)` —
  one issue's `Outcome`. An identity that is not an observed in-scope issue
  yields UNKNOWN `unobserved_issue` (it cannot prove "no dependencies");
  its outgoing edges, if any, are still classified.

`policy` is the validated `Policy::DependencyPolicy`; `nil` means the frozen
default completion list `["completed"]`. A wrong input type is a caller
contract violation (`ArgumentError`). Inputs are never mutated or frozen.

`Outcome(result, reasons, blockers)`:

- `result` — `:resolved`, `:blocked` or `:unknown`;
- `reasons` — frozen, deduplicated reason codes in canonical order;
- `blockers` — unique identities of the blocked direct prerequisites, sorted
  by scoped identity UTF-8 bytes.

## Completion semantics (frozen)

A prerequisite target is **complete** only when it is an observed in-scope
issue that is `closed` with `state_reason` in the policy's
`completed_state_reasons` (default `["completed"]`). Per direct edge:

| Observation | Effect |
| --- | --- |
| target is complete | no contribution |
| target `closed` with `not_planned` or `duplicate` (not configured complete) | BLOCKED `incomplete_prerequisite`, target is a blocker |
| target `closed` with `nil` or any other reason not in the completion list | UNKNOWN `unknown_closure_reason` |
| target not closed (e.g. `open`) | BLOCKED `incomplete_prerequisite`, target is a blocker |
| target state is `nil` (unobserved) | UNKNOWN `missing_target_state` |
| target is a member of an unresolved cycle | BLOCKED `cyclic_prerequisite`, target is a blocker |
| target is `nil` (retained `target_ref` only) | UNKNOWN `unresolved_target` |
| target identity is not observed or outside the snapshot scope | UNKNOWN `out_of_scope_target` |
| the resolved issue itself is not observed or is outside scope | UNKNOWN `unobserved_issue` |

**Precedence**: the scope check (target nil, unobserved, out-of-scope)
precedes cycle membership. A target that is not an observed in-scope issue
is UNKNOWN `out_of_scope_target` even when its identity takes part in a
cyclic subgraph, and it is never a blocker identity.

An unknown closure reason is never promoted to complete and never becomes a
blocker identity. Only `closed` plus a configured completion reason proves
completion; `not_planned`/`duplicate` are the frozen vocabulary of closures
that definitively are **not** completions. Configuring `completed_state_reasons`
to include one of them makes it a completion instead.

## Cycles

A node is **unresolved** when it is not closed-complete (missing state,
open, non-completion closure, or unknown closure reason). An **unresolved
cycle** is a set of unresolved nodes where each member can reach itself
through edges between unresolved nodes only. Every unresolved cycle member
blocks its dependents: an edge whose target is an unresolved cycle member is
BLOCKED `cyclic_prerequisite` with the target as blocker (a self-cycle blocks
itself). A cycle whose members are all complete blocks nothing.

## Authorized-scope boundaries

Only observed in-scope issues can become resolved or blocked targets. A
target identity that is not observed in the snapshot or whose repository is
outside `snapshot.scope` yields UNKNOWN `out_of_scope_target` and is never
added to `blockers` — resolution never broadens the observation scope.

## Aggregate fold (frozen)

- Any definite blocker (incomplete prerequisite, non-completion closure,
  unresolved cycle member) yields **BLOCKED**.
- Otherwise any unknown (unresolved target, out-of-scope target, missing
  target state, unknown closure reason) or incomplete `coverage.dependencies`
  yields **UNKNOWN**.
- Otherwise **RESOLVED** — all dependencies complete and fully observed, or
  no dependencies with complete dependency coverage.

Known blockers are preserved alongside unknown evidence: a candidate with
both an open prerequisite and an unknown closure reason is BLOCKED with both
reasons and the open blocker listed. `coverage.dependencies != complete`
always records `incomplete_dependency_coverage` (and yields UNKNOWN when no
definite blocker exists).

Canonical reason order (blockers first, then unknowns):

```text
incomplete_prerequisite
cyclic_prerequisite
unresolved_target
out_of_scope_target
unobserved_issue
missing_target_state
unknown_closure_reason
incomplete_dependency_coverage
```

Resolution evaluates **direct** prerequisite edges for each issue; transitive
blocking emerges because every observed issue is resolved independently.

## Record-fold parity and known limitation

Under the default completion policy the resolver result and blocker set equal
the frozen `Selection::Record.dependency_aggregate` /
`dependency_blockers` fold (issue #3) for every **observed in-scope** issue
of a valid `dan.snapshot/v1` (loading enforces that every issue and every
resolved target is observed and within scope), proved over every fixture
case; record emission (issue #12) can therefore reuse this resolver. The
record fold is only defined for validated snapshots; for hand-built
snapshots containing unobserved or out-of-scope identities the resolver is
strictly fail-closed (`out_of_scope_target` / `unobserved_issue`).

The frozen record verification fold hardcodes `completed` and does not read
`policy.completed_state_reasons`. A non-default `completed_state_reasons`
configuration changes resolution outcomes as documented above, while record
verification still assumes the default — updating the record fold for
non-default completion policy is a follow-up outside this issue.

## Fixtures

`test/fixtures/dependency/graphs.json` — 14 snapshots covering chains,
diamonds, self-cycle, mixed cycle, all-complete cycle, closed reasons
(`completed`/`not_planned`/`duplicate`/unknown/missing state), missing
targets, incomplete dependency coverage with and without blockers,
cross-repository complete targets, duplicate edges and no dependencies.
