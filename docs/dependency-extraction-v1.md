# Dependency Extraction Contract v1

Status: **Frozen for v0.1 by the issue #8 PR** (technical-spec section 8, D-05).
This document fixes the extraction contract that turns raw source facts into
normalized `dan.snapshot/v1` dependency edges. Graph *resolution* semantics
(cycles, completion reasons, blockers) live in Core and are owned by the
dependency-resolution issue, not here.

## Layers

Extraction is a pure Core library (`Dan::Dependency`). It performs no network,
process, environment, clock or filesystem access. The GitHub observation
adapter (a later issue) supplies the raw facts and maps the extraction result
into the snapshot:

```text
GitHub-native dependency records ─┐
                                  ├─ Dan::Dependency::Extract ─> edges + unresolved
Issue bodies (Markdown sections) ─┘
```

## Public surface

- `Dan::Dependency::Reference.scan(text, source_host)` — scans one line of
  issue text into reference tokens.
- `Dan::Dependency::Extract.run(issues:, scope:, policy:, native_refs: [])` —
  returns `Extraction` with:
  - `edges` — frozen array of `dan.snapshot/v1` `DependencyEdge` values;
  - `unresolved` — frozen array of `Unresolved` entries
    (`source`, `reason_code`, `reference`), the extraction-level evidence that
    no edge can express.

`policy` is the validated `repository_policy.dependencies`
(`Dan::Policy::DependencyPolicy`): the ordered strategy list plus the
closed-state completion reasons (completion reasons are resolution concerns
and are not used by extraction).

## Reference grammar (frozen)

Only three token forms are dependency references; everything else in an issue
body is literal text and is never interpreted:

| Form | Shape | Named host / repository |
| --- | --- | --- |
| bare | `#N` | the source issue's own host and repository |
| qualified | `owner/repo#N` | the source issue's host, the named repository designator |
| URL | `https://host/owner/repo/issues/N` | the host and repository designator in the URL |

`N` is a display number of 1–10 digits, at least 1, with no leading zero: a
leading-zero run (`#007`) is never normalized into a different number. A digit
run that fails the bounded grammar (`#0`, `#007`, an 11+-digit run, a URL with
such a number) is a **malformed reference attempt**: it is retained as
evidence (see retention below), never silently dropped and never resolved.

Token boundaries: a `#` preceded by an identifier character, `.`, `/`, `-` or
another `#` is not a reference (so `owner/repo#N` is one qualified token, and
`abc#12` is text). Hostnames allow letters, digits, dots and hyphens;
repository designators allow letters, digits, `_`, `.`, `-`. The designator
classes carry no length bound of their own; a raw token past the 512-byte
`target_ref` bound is retained as unrepresentable evidence (see retention).

## Markdown section strategy (`markdown_section`)

The strategy names a section heading and the meaning of an absent section
(`absent: empty` or `absent: unknown`). Bodies are scanned with exactly the
same bounded Markdown interpretation as the readiness rules: ATX headings,
fenced code blocks and HTML comments. Therefore:

- references inside fenced code blocks and HTML comments are **not** extracted;
- heading lines are structure, not reference content — references written
  inside a heading are not extracted;
- every non-blank structural line inside the section is scanned, in order; a
  line may carry multiple references.

Absent-section semantics, in order:

1. The issue's `body` is nil (unobserved): extraction emits
   `unresolved(reason: body_unobserved)` — once per issue, regardless of how
   many Markdown strategies are configured. An unobserved body can never
   prove "no dependencies".
2. The body is observed and the section is absent:
   - `absent: empty` — the complete observation proves no dependencies: no
     edges, no unresolved entries;
   - `absent: unknown` — absence is not proof: extraction emits
     `unresolved(reason: section_absent, reference: <section name>)`.
3. The section is present: every reference found is retained per the
   retention rules below.

## GitHub-native strategy (`github_native`)

The adapter supplies one `NativeRef` per observed native dependency record:
the source identity, the named host/repository designator (`nil` repository
means the source's own repository), the display number and the raw token
retained as evidence. Native references are only processed when a
`github_native` strategy is configured. A native ref whose source identity is
not an observed in-scope issue emits
`unresolved(reason: source_not_observed)` — it cannot become an edge, because
edges require observed sources.

## Resolution rules (frozen)

A reference token resolves against the observed issue index keyed by
`(host, repository designator, display_number)`, restricted to the authorized
scope passed to `run`. Resolution never broadens the scope:

1. **Resolved** — the designator and number match exactly one observed
   in-scope issue: an edge with `target` = that identity and
   `target_ref = null`.
2. **Unresolved edge** — anything else that is a bounded, well-formed or
   malformed reference attempt (unobserved number, ambiguous number — two
   observed issues sharing the same designator and display number —, designator
   outside the authorized scope, foreign host, malformed number): an edge with
   `target = null` and `target_ref` retaining the raw token. Resolution later
   treats an unresolvable target as UNKNOWN, never RESOLVED.
3. **Unrepresentable** — a raw token that cannot be carried as `target_ref`
   (empty, longer than 512 bytes, or containing control characters): no edge;
   `unresolved(reason: reference_unrepresentable, reference: <raw token>)`.

References to issues outside the selection **Filter** are extracted and
resolved normally — extraction has no Filter input; the Filter restricts
candidate selection only.

## Reconciliation of multiple sources

Strategies run in declared policy order; every strategy's references are
retained. Reconciliation is an additive union:

- exactly identical edges (same source, target, `target_ref` and origin) are
  collapsed to one;
- the same prerequisite expressed by two strategies is retained as two edges
  with distinct origins (`github_native` vs `markdown_section:<Section>`) —
  evidence is not lost, and graph resolution deduplicates prerequisites.

A "conflict" between sources cannot change a resolution outcome: resolution is
a pure function of the observation, so both records of one prerequisite carry
the same target identity.

## Canonical ordering

The `edges` array order is canonical and part of the snapshot's semantic
identity: sorted by source identity (host, repository, issue UTF-8 bytes),
then origin, then resolved-target identity, then `target_ref`; unresolved
targets sort after resolved ones. The `unresolved` array is sorted by source
identity, reason code and reference. Identical semantic inputs — including any
input ordering — therefore yield identical arrays and identical digests.

## Adapter obligations (boundary contract)

- A non-empty `unresolved` list means extraction could not prove completeness:
  the adapter must record the snapshot's `coverage.dependencies` as
  `incomplete` or `unknown` — never `complete` — so the evidence cannot
  disappear downstream.
- Edge `origin` strings are `github_native` and
  `markdown_section:<Section name>` exactly. A `markdown_section` strategy
  whose origin would exceed the `dan.snapshot/v1` `id` bound (512 bytes) is
  rejected at configuration load, never truncated.
- The adapter passes deep-frozen immutable values; extraction never mutates or
  freezes its inputs.
- A `NativeRef` whose shape violates the adapter contract (a non-String `raw`)
  raises `ArgumentError` at the boundary — a programming error, not a data
  failure. Every data failure in the facts becomes retained evidence.

## Deliberate limitations (v0.1)

- References inside headings, fenced code blocks and HTML comments are not
  extracted.
- Only the three token forms above; prose like "blocked by: twelve" is text.
- Pull-request URLs are not issue dependencies; a `/pull/` URL is not a
  reference token.
- Display-number references can only resolve against observed issues; whether
  `closed` counts as complete is a resolution concern (Core), not extraction.
