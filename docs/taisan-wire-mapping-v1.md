# Taisan Selector Wire Mapping v1

Status: **Frozen for v0.1 by the issue #17 PR** (technical-spec section 10,
D-08). This document fixes how Dan maps a Taisan Stateless external Selector
Protocol v1 request onto a selection and how it emits the response. The
bounded selector executable (argv, stdin/stdout framing, deadline, process
cleanup) is issue #18; live launcher/admission integration is issue #19,
recorded as upstream-unverifiable evidence in
[docs/results/2026-12-24-taisan-selector-integration.md](results/2026-12-24-taisan-selector-integration.md).

The normative counterpart is pinned in
`docs/pins/taisan-selector-protocol.json`: Taisan commit
`482ce118eccfb17b48d9b8c754fac2d00c8468f0`, `docs/selector-protocol.md`
(sha256 `22f1f924…`), and `docs/selector-protocol.schema.json`
(sha256 `aaffbbb8…`). The schema is vendored byte-identically as
`schemas/taisan.selector-protocol.v1.schema.json` and registered as
`taisan.selector-protocol/v1`, so Dan's tests validate every request/response
fixture against the actual Taisan schema. The pin was refreshed by issue #50
from the local-only `f09179d1` revision (absent from ttbc-dev/taisan on
GitHub; the earlier integration evidence from its local source/binary is
upstream-unverifiable); Taisan's optional `additional_verification_argv`
(#855) and `verification_writable_paths` (#672) members are now part of the
pinned contract.

## Wire constants

- `protocol_version` = `"1"`, `capabilities` = `["grouped_sources_v1"]`
  exactly. Any other value fails with `unsupported_version` /
  `unsupported_capability` before schema validation.
- v0.1 emits **singleton candidates** (one source per candidate): Dan maps
  one issue to one Work; grouping is out of scope.
- Bounds follow the pinned protocol (1–64 repositories, `max_candidates`
  1–32, strict wire strings with no Unicode control characters
  U+0000–U+001F or U+007F–U+009F, required nullable fields).

## policy_revision resolution and task defaults

A request carries `policy_revision` — never a policy body. Dan resolves it
against one `dan.selector-policy/v1` registry document
(`schemas/dan.selector-policy.v1.schema.json`):

```json
{
  "schema": "dan.selector-policy/v1",
  "selector": "dan",
  "selector_version": 1,
  "policy_revision": 7,
  "config": { "schema": "dan.config/v1", "repository_policy": { "readiness": { "rules": [], "allow_empty": true } }, "selection_profiles": {} },
  "profile": null,
  "task_defaults": { "constraints": ["Do not change public interfaces."] }
}
```

Resolution is exact-match and fail-closed (`Wire.resolve_policy`):

| Condition | Failure code |
| --- | --- |
| `protocol_version` != `"1"` | `unsupported_version` |
| `capabilities` != `["grouped_sources_v1"]` | `unsupported_capability` |
| request fails the pinned Taisan schema (the `#/$defs/request` member — a structurally valid success or failure message is not a request) | `invalid_request` |
| request strings exceed the normative UTF-8 byte bounds (schema `maxLength` counts characters; the receiver must enforce the byte limits) | `input_limit` |
| registry fails `dan.selector-policy/v1` | `invalid_request` |
| `selector`, `selector_version` or `policy_revision` differs from the registry | `invalid_request` |
| embedded `config` fails `dan.config/v1` validation | `invalid_request` |
| non-null `profile` is not a configured profile | `invalid_request` |

No guessed, partial or widened policy is ever produced. **Any semantic change
to the embedded config, profile or task defaults increments
`policy_revision`** and requires a new registry document; `selector_version`
increments only when selection semantics change. The launcher binds the
expected selector/selector_version and the revision it expects the adapter to
honour.

Task defaults are exactly `task_defaults.constraints` in v0.1:
`verification_argv` and `required_permissions` always come from the request,
and `task.intent` is derived deterministically from candidate facts (below).
The optional request members `additional_verification_argv` and
`verification_writable_paths` are validated fail-closed and echoed verbatim
into `task` only when non-empty: a non-empty `additional_verification_argv`
requires a non-empty primary `verification_argv`, and
`verification_writable_paths` must be normalized relative in-tree paths with
no duplicates or ancestor/descendant nesting (Taisan
`validate_verification_writable_paths`). Requests declaring neither member
produce the exact pre-change response bytes.

## Deterministic task.intent derivation

`Wire.intent_for(issue)`:

1. Take the issue's observed `title`. Fold every run of Unicode control
   characters (U+0000–U+001F, U+007F–U+009F — note that `dan.snapshot`
   `boundedText` permits tab/newline, while Taisan wire strings do not) into
   one space, then trim leading and trailing Unicode whitespace.
2. If the result is empty (missing or whitespace-only title), use the
   deterministic fallback: `"Address issue #" + display_number` when the
   display number is non-null, otherwise
   `"Address issue " + host + "/" + repository + "/" + issue`.

The result is 1–16,384 bytes, has at least one non-whitespace character, and
contains no control characters. It is propagated verbatim into the submit
intent; Dan adds no template, timestamp, rank or LLM rewriting.

## Request-bound fields (provenance classes)

| Wire field | Provenance |
| --- | --- |
| `request_id` | echoed exactly in success and failure responses; `null` in a failure only when the value is not a safe bounded wire id; `Wire.success_response` raises rather than emit an unsafe id (the adapter need not echo an unparseable or overlong request ID) |
| `selector`, `selector_version`, `policy_revision` | echoed exactly on every candidate (already agreed with the registry) |
| `sources` | adapter-observed facts: singleton `issue` with scoped repository, the **Taisan-facing issue identity rule** below and **required nullable `display_number`**, exact `revision`, and the retained `s1-issue-v1` `content_digest` |
| `task.intent` | deterministic derivation above |
| `task.constraints` | sorted distinct by UTF-8 bytes of `request.task_constraints ∪ registry.task_defaults.constraints`; always includes every request constraint |
| `task.verification_argv` | exact copy of the request's ordered argv |
| `task.additional_verification_argv` | emitted only when the request declares a non-empty value; exact verbatim copy of the ordered argv vectors (order is semantic) |
| `task.verification_writable_paths` | emitted only when the request declares a non-empty value; exact verbatim copy of the ordered normalized paths |
| `required_permissions` | sorted distinct by UTF-8 bytes, equal to the request's permission set (provenance, not a grant) |
| `provenance.snapshot_cursor` | always `null` (Dan has no source cursor in `dan.snapshot/v1`) |
| `provenance.fetched_unix_seconds` | epoch seconds of the retained `observed_at` (fraction truncated) computed by pure civil-date arithmetic — no clock read; `null` when absent, unparseable, an impossible calendar date (e.g. February 30) or pre-1970 (negative seconds, which the pinned schema's `minimum: 0` rejects) |

Emitted candidates and responses carry **private copies** of every
request- and domain-supplied string, of the failure `error.code`, and of
the candidates array, so mutating the inputs after `Wire.propose` /
`success_response` / `failure_response` cannot change an emitted field or
leave a computed proposal-v1 key stale. Copied strings are tagged UTF-8
(the wire encoding), so an input carrying the same bytes under a
different encoding tag cannot leak a tag that JSON serialization would
reject.

Candidates keep Dan rank order; the response never exceeds
`request.max_candidates` (exceeding raises before emission). A missing,
non-integer or out-of-range `max_candidates` is not a protocol bound, so
`Wire.success_response` raises rather than emit an unbounded response —
the same fail-closed rule as `request_id`. Combining
request and default constraints beyond 64 entries, any single constraint
beyond the 4,096-byte bound, or an intent beyond the byte bound fails with
`member_limit` rather than truncating. (Request-supplied constraints
that exceed the normative byte bound are rejected earlier — as
`input_limit` — by the request bound check; a single oversized
constraint only reaches `member_limit` when it comes from the registry
defaults.)

## Purity and validation responsibility

`lib/dan/taisan` has no network, process, environment or clock access and no
direct filesystem I/O. The only file reads are the frozen schema documents
loaded through `Dan::Schema` (the pinned Taisan schema and
`dan.selector-policy/v1`) and the stdlib `digest` lazy require.

The wire helpers produce schema-shaped values and validate the request
against the pinned Taisan schema; validating the complete final response
against the pinned schema before writing stdout is the executable's
responsibility (issue #18), and the fixtures here are validated against the
pinned schema in the test suite.

## Source binding and digests

**Issue identity rule (issue #51)**: Dan's snapshot identity for an issue is
scoped and opaque — for the GitHub adapter `(github.com, repository node_id,
issue node_id)` — and stays unchanged internally (selection records, evidence
sidecars and request exclusion matching keep using it). Taisan's GitHub
adapter resolves the source-binding issue id as a **positive decimal u64**
(`workloop-github/src/gh_cli.rs::read_issue`) and refuses opaque node ids.
Therefore every emitted Taisan source-binding `sources[].issue.issue` is the
issue's captured `display_number` rendered as a decimal ASCII string with no
leading zeros (for fixture issue #11 with node id `I_kwDO_issue1`: `"11"`),
while `sources[].issue.display_number` retains the integer metadata.

- **Fail closed**: if a selected issue has no usable display number (null,
  non-integer, less than 1, or greater than the u64 maximum), `Wire.propose`
  returns `internal_error` with bounded detail `unusable_issue_identity` and
  emits no candidate; the selector reports one bounded failure response and
  no partial candidates/sidecar. No identity is guessed from the opaque id.
- **Proposal key**: `proposal_key` hashes the emitted source bindings, so it
  uses the decimal identity and matches Taisan's `semantic_payload` over the
  same emitted `sources` (proved by an independent semantic-payload
  recomputation test naming issue #51). Changing the wire identity changes
  the proposal key.
- **Exclusions**: the selector resolves a Taisan `excluded_sources` entry
  whose `issue` equals the emitted Taisan identity of an observed snapshot
  issue in the same scoped repository (the positive decimal display number,
  e.g. `"11"` for `I_kwDO_issue1`) to that issue's internal scoped identity
  before selection, preserving the entry's `display_number`. Such an entry
  blocks the issue regardless of `display_number` (including null). Entries
  naming the opaque snapshot identity still match by scoped identity, and
  entries with a non-null `display_number` still match by number within the
  same scoped repository; entries naming no observed issue are retained
  verbatim. Entries resolving to the same internal scoped identity are
  merged only when their `display_number` metadata is compatible; a
  conflicting non-null `display_number` is rejected fail-closed as
  `invalid_request`. The retained `dan.selection-record/v1` exclusions
  therefore carry the resolved internal scoped identities (record
  verification and replay use the same identities).

**`s1-issue-v1` content digest** (`Wire.issue_content_digest(title, body)`):
SHA-256 over the bytes `"s1-issue-v1:" + title + "\n" + body` — the same rule
as Taisan `workloop_core::issue_content_digest`. A candidate whose retained
`content_digest` contradicts the recomputed digest of its observed
`title`/`body` is refused (`internal_error`, detail
`content_digest_mismatch`); a source missing `revision` or `content_digest`
is refused (`internal_error`, detail `unbound_source`).

**`proposal-v1` key** (`Wire.proposal_key`): SHA-256 over
`"proposal-v1:" + canonical_json(payload)` where the payload is the frozen
semantic object:

```json
{
  "schema": "proposal-v1",
  "selector": "dan",
  "selector_version": 1,
  "policy_revision": 7,
  "sources": [
    { "host": "github.com", "repository": "opaque-repo-a", "issue": "11",
      "revision": "rev-1001", "content_digest": "ace9a8bd…" }
  ],
  "task": { "intent": "Add rate limiting",
            "constraints": ["Do not change public interfaces.", "Run the full test suite."],
            "verification_argv": ["bundle", "exec", "rake"] },
  "required_permissions": ["read_repository", "workspace_write"]
}
```

`task.additional_verification_argv` and `task.verification_writable_paths`
join this semantic object only when the task declares them non-empty,
mirroring Taisan `semantic_payload`; a task declaring neither keeps the
pre-change key recipe exactly.

Canonical JSON sorts object keys recursively with compact separators, UTF-8
strings (raw UTF-8, standard escapes) and integer notation — the same bytes
Dan's `Schema::CanonicalJson` and Taisan's `canonical_json` emit.
`request_id`, `deadline_unix_ms`, rank, timestamps, cursors and
`display_number` are excluded from identity. Golden vectors proved in the
test suite:

- Taisan's documented grouped example key
  `b636ae575bbef3269289f01a74a10fe1b10502572e1fe40bf6426c2798f57447`
  (recomputed by `Wire.proposal_key`, proving algorithm parity with the
  Taisan implementation);
- Dan singleton fixture key
  `a49da6a1b3afb4329ffc90ba2e6a92eb3b8aa247dda2d99e3125368e2d04bd5d`
  (`test/fixtures/taisan/success-response.json`, whose snapshot issue has
  opaque identity `I_kwDO_issue1` and display number `11`; the emitted
  source identity is `"11"`);
- Dan optional-member singleton fixture key
  `175e060222e3178a4e8710b7d760e155f80da62e4043017f2d6150b5f87318aa`
  (`test/fixtures/taisan/success-response-optional.json`), plus golden
  vectors for each optional member alone and for empty declarations keeping
  the legacy key;
- Taisan's `s1-issue-v1` vector `("a title", "a body")` =
  `a3822a0c4ff071ac92ea31e44a9fd1715fba33e650e7c4aa6f633e546dc3655e`.

## Failure responses

`Wire.failure_response` emits `protocol_version: "1"`, echoed-or-null
`request_id`, `status: "error"` and `error: {code, message}` with one of the
pinned codes. Messages are fixed, bounded (≤ 256 bytes), redacted
explanations — no secrets, source bodies, environment data or raw child
errors. A caller-supplied message is used only when it fits the wire bounds;
otherwise the fixed message for the code is used. Bytes are interpreted as
UTF-8 (the wire encoding): a `request_id` or message that is not valid UTF-8
is unsafe and echoes `null` / falls back to the fixed message rather than
raising.

## Compatibility and mismatch blockers

- **Pinned revision**: Taisan commit `482ce118` (protocol version 1,
  `grouped_sources_v1`). A later Taisan protocol change requires a new
  revision of this mapping, updated pin and updated fixtures.
- **Optional task members**: the pinned schema defines
  `additional_verification_argv` (#855) and `verification_writable_paths`
  (#672). Dan validates their bounds/grammar fail-closed, echoes them
  verbatim only when the request declares them non-empty, and includes them
  in the proposal-v1 key only when non-empty. The earlier
  `task.verification_writable_paths` mismatch blocker is resolved and the
  pin records no remaining mismatches.
- **Grouping**: the pinned protocol permits grouped candidates; v0.1 emits
  singletons only (`sources.length == 1`), which `grouped_sources_v1`
  permits.
- **Intent and task defaults**: the protocol leaves `task.intent` to the
  adapter; this mapping freezes the derivation above. Taisan's reference
  selector derives its own intent from its own policy — Dan's values are
  not expected to match the reference selector's, only to satisfy the
  protocol.
- **Live launcher behavior**: reproducible upstream launcher/admission E2E
  is recorded in
  [docs/results/2026-12-28-taisan-upstream-integration.md](results/2026-12-28-taisan-upstream-integration.md)
  against GitHub-verifiable Taisan `482ce118` (CRuby 4.0.10, CRuby 3.4.13,
  frozen oracle and the released native macOS `dan-selector`) and current
  main `3d32c17c` (CRuby 4.0.10 and the released native macOS `dan-selector`;
  identical protocol docs/schema): all 7
  `test/test_taisan_integration.rb` scenarios pass, including valid
  singleton mapping/re-observation, dedup exclusions, sidecar correlation,
  Dan failure responses, malformed/wrong-key whole-response rejection,
  monotonic timeout, expired-deadline wire rejection and the ownership race
  (`capacity_deferred`/`ineligible`, no new Work).
  Issue #72 additionally re-verified byte-identical selector wire/sidecar and
  product outputs across CRuby 3.4.13, 4.0.10, 4.1.0, the 4.1.0 frozen-string oracle
  and both native targets with the unchanged Spinel pin (see
  [docs/results/2026-12-30-ruby-4.1-verification.md](results/2026-12-30-ruby-4.1-verification.md)).
  The earlier issue #19 run used a local-only commit `f09179d1` (source
  commit and binary SHA-256 in
  [docs/results/2026-12-24-taisan-selector-integration.md](results/2026-12-24-taisan-selector-integration.md);
  absent from ttbc-dev/taisan on GitHub) and is **upstream-unverifiable**
  history; issue #59 later re-ran the reproducible upstream integration
  against `482ce118` and `3d32c17c`. The
  optional `test/test_taisan_integration.rb` leg skips unless `TAISAN_BIN` is
  set, so CI does not execute a live launcher.

## Fixtures

`test/fixtures/taisan/`:

| File | Content |
| --- | --- |
| `snapshot.json` | `dan.snapshot/v1` observation whose issue `content_digest`s equal the recomputed `s1-issue-v1` digests |
| `request.json` | Taisan request with unsorted `required_permissions` and one exclusion |
| `request-optional.json` | same request declaring `additional_verification_argv` and `verification_writable_paths` |
| `policy-revision.json` | `dan.selector-policy/v1` registry resolving revision 7 |
| `success-response.json` | singleton success response built from the fixtures; key is the legacy golden vector |
| `success-response-optional.json` | singleton success response echoing the optional task members; key is the optional-member golden vector |
| `empty-response.json` | successful scan with no candidates (distinct from failure) |
| `failure-response.json` | `invalid_request` failure echoing `request_id` |

All six wire fixtures validate against the vendored pinned Taisan schema.
