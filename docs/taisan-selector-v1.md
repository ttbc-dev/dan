# Taisan Selector Executable v1

Status: **Frozen for v0.1 by the issue #18 PR** (technical-spec section 10,
D-08). This document fixes the bounded direct-argv selector executable that
speaks Taisan Selector Protocol v1. The wire mapping and golden vectors are
frozen in [taisan-wire-mapping-v1.md](taisan-wire-mapping-v1.md); the
normative protocol/schema pin is `docs/pins/taisan-selector-protocol.json`
(Taisan main `482ce118`, including the optional
`additional_verification_argv` and `verification_writable_paths` members).
The vendored schema `schemas/taisan.selector-protocol.v1.schema.json` is a
byte-identical copy of Taisan `docs/selector-protocol.schema.json` at that
commit; Taisan licenses the project as **MIT OR Apache-2.0** with no
schema-specific exception at the pinned revision (`Copyright (c) 2026
Shimpei Takamatsu`). Attribution and license texts are in `NOTICE`,
`THIRD_PARTY.md`, `licenses/taisan-MIT.txt`, `licenses/taisan-Apache-2.0.txt`
and [docs/licensing.md](licensing.md).
Reproducible live Taisan launcher/admission integration evidence against
upstream `482ce118` (CRuby 4.0.10, CRuby 3.4.13, frozen oracle and the
released native macOS `dan-selector`) and current main `3d32c17c` (CRuby
4.0.10 and the released native macOS `dan-selector`) is recorded in
[docs/results/2026-12-28-taisan-upstream-integration.md](results/2026-12-28-taisan-upstream-integration.md).
The earlier issue #19 run in
[docs/results/2026-12-24-taisan-selector-integration.md](results/2026-12-24-taisan-selector-integration.md)
is upstream-unverifiable because it used a local-only Taisan commit
`f09179d1` absent from ttbc-dev/taisan on GitHub (see that results doc for the
recorded source/binary); it is retained as historical evidence.

## Entry point and configured argv

```text
exe/dan-selector --policy PATH --snapshot PATH [--sidecar PATH]
```

- The executable is launched through a direct argv vector (no shell). `ARGV`
  is bounded to 1–64 nonempty strings, 4,096 bytes each and 16,384 bytes
  total, valid UTF-8 with no Unicode control characters U+0000–U+001F or
  U+007F–U+009F.
- `--policy PATH` (required) is one `dan.selector-policy/v1` registry
  document. `--snapshot PATH` (required) is one read-only
  `dan.snapshot/v1` observation file from the configured source adapter.
  `--sidecar PATH` (optional) is the caller-configured evidence path.
- Options accept `--name value` and `--name=value`. A separate-token value
  beginning with `--` is a missing value (use `--name=value` for such a
  path). Unknown options, duplicates, missing values, positional arguments,
  an empty value, and a sidecar path resolving to the policy or snapshot
  path are argv errors: **exit 64**, empty stdout, one fixed bounded stderr
  diagnostic. Argv errors are not wire responses.
- The launcher supplies no snapshot inside the request. The selector reads
  only the caller-configured policy/snapshot files and never scans other
  repositories. Source scope is exactly the request's `repositories` set.
- There is no network write, tracker write, execution authority, daemon
  state or implicit credential read. Taisan retains freshness, dedup,
  concurrency and execution authorization.

## Request framing and validation

stdin is read through EOF with a hard bound of **1,048,576 bytes** (the
protocol's serialized request bound, including leading/trailing whitespace).
The first failure in this order produces one `status: "error"` response:

| Order | Condition | Failure code |
| --- | --- | --- |
| 1 | stdin bytes > 1,048,576 | `input_limit` (`request_id: null`) |
| 2 | empty, invalid UTF-8, BOM, duplicate object keys, trailing content, multiple JSON values, non-object root | `invalid_request` |
| 3 | `protocol_version != "1"` | `unsupported_version` |
| 4 | `capabilities != ["grouped_sources_v1"]` | `unsupported_capability` |
| 5 | fails the pinned `#/$defs/request` schema | `invalid_request` |
| 6 | fails normative UTF-8 byte bounds (ids/task strings/argv totals/permissions/writable paths/additional argv) | `input_limit` |
| 7 | nesting depth over 16 containers, exclusions outside `repositories`, duplicate exclusion scoped identities even with differing display metadata, invalid `verification_writable_paths` grammar/duplicates/nesting, or non-empty `additional_verification_argv` with an empty primary `verification_argv` | `invalid_request` |

JSON numbers for integer fields must use integer notation; fraction/exponent
notation fails the schema. A failure response echoes `request_id` only when
it is a safe bounded wire id (valid UTF-8, 1–512 bytes, no control
characters); otherwise `request_id` is `null`.

A **recognized wire response always exits 0**, including every failure
response. A nonzero exit is a transport failure, not a wire failure.

## Policy resolution and source observation

- `--policy` is read through EOF bounded to 1,048,576 bytes and parsed with
  the strict duplicate-key-rejecting JSON parser. Unreadable, oversize or
  malformed registry documents are `invalid_request`; `Wire.resolve_policy`
  resolves `policy_revision` exact-match only (selector/version/revision
  mismatch, invalid profile/config, invalid task defaults are
  `invalid_request`; no guessed or widened policy exists).
- `--snapshot` is read with `Dan::Adapters::SnapshotFile.read` (16 MiB /
  2,000,000-node bounds, `require_regular: true`). Read/parse/schema/loader
  failure is `source_unavailable`. The snapshot scope must equal the request's
  `repositories` set exactly; a mismatch is `source_unavailable`.
- Both `--policy` and `--snapshot` inputs must resolve to regular files (a
  symlink resolving to a regular file is accepted). The path is stat-checked
  as a regular file before open, opened non-blocking, and the opened descriptor
  is re-verified as regular before the bounded read, so FIFO, socket, device,
  directory or unattended-stream paths fail closed as `invalid_request`
  (`--policy`) or `source_unavailable` (`--snapshot`) without blocking before
  any deadline check.
- Request `excluded_sources` (up to the pinned protocol bound of 4096
  unique scoped identities) become caller exclusion `IssueRef`s and can
  only block. An entry whose `issue` equals the emitted Taisan identity of
  an observed snapshot issue in the same scoped repository (the positive
  decimal display number) is resolved to that issue's internal scoped
  identity before selection, preserving `display_number`; it blocks even
  when `display_number` is null, and the retained record stores the resolved
  internal identity. Entries resolving to the same internal scoped identity
  are merged only when their `display_number` metadata is compatible; a
  conflicting non-null `display_number` makes the request `invalid_request`.
  They are passed to the shared `Selection::Service.run` with
  the registry's validated config, resolved profile, `max_candidates` and
  the request's deadlined rule host. The Core pipeline is never
  reimplemented in this executable, and the retained
  `dan.selection-record/v1` exclusions bound matches the same 4096 limit.
- Candidate construction uses the frozen `Wire.propose` mapping only, in Dan
  rank order, one source per proposal (singletons). Any candidate mapping
  failure fails the **whole** invocation; no earlier valid candidate is
  emitted.

## Deadline ownership

`deadline_unix_ms` is converted once into an absolute monotonic deadline
(`clock.monotonic + (deadline_unix_ms - wall_ms) / 1000`). A deadline at or
before the adapter's wall clock yields `deadline_exceeded`; a deadline more
than 300,000 ms ahead of the adapter's wall clock violates the protocol bound
and yields `invalid_request`.

The monotonic deadline is checked before and after the policy read/resolve,
after the snapshot read, before and after `Selection::Service.run`, around
proposal mapping, after response framing, around the sidecar write and while
waiting for the sidecar directory advisory lock (non-blocking lock attempts
are retried only until the deadline, with each retry sleep clamped to the
remaining budget). After the install lock is released, the success path
performs a final deadline check before discarding the prior-evidence backup
and before emitting the response. Policy and snapshot reads are regular-file
verified and non-blocking so a special-file path cannot stall the invocation
before a deadline check runs. The
same monotonic deadline is nested into `Dan::Adapters::RuleHost` so every
custom-rule process exchange is clamped by `min(per_rule_limit, remaining
invocation budget)` and the rule process group is terminated on expiry.
Reaching the deadline at any stage yields one `deadline_exceeded` failure
response, taking precedence over any other failure code the same stage
also produces (invalid policy/registry, invalid rule host, selection
error, response/sidecar bound or sidecar write failure); no truncated
observation, partial candidate list or success response is ever emitted.
The launcher's own monotonic timer remains the outer enforcement point.

## Response validation and bounds

- Every success response is built with `Wire.success_response` and validated
  against the pinned Taisan schema (`taisan.selector-protocol/v1`) plus the
  16-container nesting bound before emission. Serialized stdout bytes must
  not exceed **4,194,304 bytes**; exceeding that fails the whole invocation
  with `member_limit`, never truncation.
- Request-bound fields keep the frozen provenance mapping: exact echo of
  `request_id`, `selector`, `selector_version`, `policy_revision`;
  sorted-distinct constraints equal to request ∪ registry defaults;
  verification argv equal to the request order; optional
  `additional_verification_argv` and `verification_writable_paths` echoed
  verbatim only when declared non-empty; sorted-distinct permissions
  equal to the request permission set; source binding with required
  nullable `display_number`, exact revision and `s1-issue-v1` content
  digest; provenance cursor `null` and pure-calendar
  `fetched_unix_seconds`. The proposal-v1 key is computed by `Wire` exactly
  as the launcher recomputes it.
- stdout carries exactly one canonical UTF-8 JSON response followed by one
  newline, and nothing else. stderr stays empty on every wire response (argv
  and transport errors use one fixed bounded ASCII diagnostic). Failure
  codes use the pinned vocabulary and fixed redacted messages (≤256 bytes):
  no paths, exception text, source bodies, credentials or raw child output
  reach either stream.

## Evidence sidecar

The complete `dan.selection-record/v1` record is written only to
`--sidecar PATH` (when configured), as canonical JSON plus one newline, on
successful selection (including an empty valid selection). It is written
atomically: a random exclusive temp file in the target directory
(`O_CREAT|O_EXCL|O_NOFOLLOW`, mode 0600) is written and renamed over the
destination; failure cleans up the temp file and turns the invocation into
one `internal_error` failure response with no success output. Sidecar bytes
are bounded to 64 MiB. The record's stored semantic digest verifies the
evidence; its operational envelope records the request id only. The wire
response never carries selection-record evidence or unsupported fields, and
a failed invocation writes no success sidecar — except when a post-install
rollback itself fails with an IO error (or another writer has already
replaced the destination): the invocation still returns its failure code and
preserves the backup hardlink for recovery, and consumers must treat the
failure response as authoritative rather than a leftover sidecar as success
evidence.

Concurrent invocations share no writable state except an explicitly
caller-provided sidecar path; random exclusive temp names prevent interleaved
partial evidence. Hidden temp and backup sibling basenames truncate the
destination basename prefix on a UTF-8 character boundary so the leading dot,
the role infix and the 32-hex random suffix stay within the common 255-byte
NAME_MAX; a valid destination whose basename is near that limit still
installs, cleans up its backup and rolls back on deadline expiry. The final
install and deadline rollback are serialized
with an advisory lock on the sidecar directory; install lock acquisition is
retried without blocking past the invocation deadline, and a rollback that
re-acquires the lock after the install lock was released waits at most a
fixed short rollback budget (a fixed number of non-blocking retries at the
poll interval; the invocation deadline may already have expired), so
rollback never blocks indefinitely. A
deadline rollback restores
prior evidence (or removes the newly installed file) only when the path still
refers to the inode this invocation installed; it never unlinks another
invocation's or a pre-existing sidecar by path name, and pre-existing
evidence is preserved across a failed post-install deadline check. If the
rollback cannot restore because of an IO error, because another writer
already replaced the destination, or because the rollback lock could not be
acquired within that fixed budget, the backup hardlink is retained as the
recoverable copy of prior evidence (and the leftover installed sidecar in the
no-prior-evidence case is documented above). Preserving pre-existing
sidecar evidence uses a hard link (or a copied symlink for a symlink destination) in
the sidecar directory; on a filesystem without hard-link support, overwriting
an existing sidecar fails closed as `internal_error` rather than risking
unrecoverable prior evidence. A directory or any other non-regular,
non-symlink destination (FIFO, socket, device node) fails closed as
`internal_error` before install and is left untouched. A prior-evidence backup
cleanup failure after install also rolls the install back instead of reporting
success and yields `internal_error` (or `deadline_exceeded` when the deadline
expired); temp-file cleanup on an already-failing invocation is best-effort and
the failure response stays authoritative. The advisory lock serializes
cooperating selector invocations, but the inode check and rollback
rename/unlink (and the backup lstat/link step) are not atomic against a
non-cooperating external writer, so a narrow check-then-act window remains for
external replacements. Because the prior-evidence backup must stay
recoverable until the final deadline check, that check precedes the single
backup unlink; an expiry observed only after that unlink does not change the
success response.

## Taisan launcher integration

Taisan 0.4.x binds the selector through the `[intake.selector]` table of its
TOML installation profile. The binding is a direct argv vector (no shell)
whose `argv` invokes this executable with caller-configured policy and
snapshot paths; `adapter` and `selector_version` bind the request selector
identity, and `policy_revision` must match the registry document. The
profile's `task_constraints`, `verification_argv` and `required_permissions`
become the request's task defaults:

```toml
[intake.selector]
adapter = "dan"
selector_version = 1
policy_revision = 7
argv = ["/path/to/ruby", "/path/to/dan/exe/dan-selector",
        "--policy", "/path/to/policy.json",
        "--snapshot", "/path/to/snapshot.json",
        "--sidecar", "/path/to/record.json"]
task_constraints = ["Run the full test suite."]
verification_argv = ["bundle", "exec", "rake"]
required_permissions = ["workspace_write", "read_repository"]
```

`taisan intake` launches that vector once under the profile's
`timeout_seconds` monotonic deadline, validates the complete response (echo
correlation, proposal key recomputation, task/permission/scope/exclusion
rules) before any submit, and admits each valid candidate through the normal
submit path. A malformed response, adapter failure response, expired
deadline or ownership conflict admits zero Work. The launcher's deadline and
process-group cleanup remain the outer bound; the evidence sidecar section
above defines success, rollback and preserved-backup behavior. The optional
integration leg in
`test/test_taisan_integration.rb` drives a real `taisan` binary and launches
this executable for the mapping, Dan failure and ownership scenarios when
`TAISAN_BIN` is set; malformed-response, forged-key and launcher-timeout
scenarios substitute adversarial selectors to exercise the launcher's
rejection paths. Without `TAISAN_BIN` the tests skip explicitly.

## Failure code summary

| Wire code | Produced when |
| --- | --- |
| `unsupported_version` / `unsupported_capability` | request protocol header differs from v1 / exact capability set |
| `invalid_request` | malformed framing, schema/byte/cross-field rejection, unresolved or invalid policy registry/config/profile, deadline outside protocol window, invalid selection input |
| `input_limit` | serialized request > 1,048,576 bytes or normative request string/count bounds exceeded |
| `member_limit` | a complete candidate cannot fit wire member bounds, or the whole response would exceed 4,194,304 bytes |
| `source_unavailable` | policy resolved but required snapshot facts cannot be read/validated, snapshot scope differs from the request, or the selection cannot establish required source facts (incomplete observation/missing sort or mandatory-predicate fact) |
| `deadline_exceeded` | deadline already expired or reached at any budgeted stage, including nested custom-rule exchange and sidecar directory lock wait |
| `internal_error` | content-digest/source-binding contradiction, unusable Taisan issue identity (missing/out-of-range display number), response validation failure, sidecar write failure, or any other unexpected selector failure |

`authentication_failed` remains part of the protocol vocabulary but is not
produced by the configured snapshot-file source; a future explicit live
source adapter maps its auth failures to that code.

## Verification and NOT RUN

- Actual Taisan launcher spawn/admission E2E, monotonic launcher timeout,
  whole-response rejection of malformed/wrong-key responses, adapter
  failure responses, expired deadline and ownership-race rejection are
  recorded in
  [docs/results/2026-12-24-taisan-selector-integration.md](results/2026-12-24-taisan-selector-integration.md).
  That evidence is **upstream-unverifiable**: it was produced from a
  local-only Taisan commit `f09179d1` and its recorded binary (local-only
  commit absent from ttbc-dev/taisan on GitHub; source/binary identified in
  that results doc), before the issue #50 pin refresh to `482ce118`; the
  separate issue #59 rerun against reproducible upstream revisions is
  recorded below.
  The mapping/re-observation, Dan failure-response and ownership-race
  scenarios launch the actual Dan executable through Taisan; the expired
  deadline check invokes the actual Dan executable directly;
  malformed-response, forged-key and timeout scenarios use adversarial
  selector stubs under the real launcher.
  The optional integration leg runs only when `TAISAN_BIN` is set; CI has no
  `taisan` binary, so the CI leg is **NOT RUN** there and skips explicitly.
- Reproducible upstream launcher/admission E2E (issue #59) is recorded in
  [docs/results/2026-12-28-taisan-upstream-integration.md](results/2026-12-28-taisan-upstream-integration.md):
  `test/test_taisan_integration.rb` passes all 7 scenarios against
  GitHub-verifiable Taisan `482ce118` (CRuby 4.0.10, CRuby 3.4.13, frozen
  oracle) and the released native `dan-selector` macOS arm64 artifact
  (SHA256 `90c196c4…`, selected through optional `DAN_SELECTOR_BIN`), and
  against current main `3d32c17c` (CRuby 4.0.10 and the same released native
  `dan-selector`; protocol docs/schema byte-identical).
  Linux x86-64 native launcher integration remains NOT RUN.
- Native/Spinel artifact build and clean-runtime parity are recorded in
  [docs/results/2026-12-26-native-artifacts.md](results/2026-12-26-native-artifacts.md):
  the actual compiled `dan-selector` and `dan` artifacts run on clean
  runtimes (no Ruby on PATH) on macOS arm64 and Linux x86-64, with selector
  wire/sidecar bytes matching the CRuby matrix and oracle. Issue #72
  additionally re-verified byte-identical selector wire/sidecar and product
  outputs across CRuby 3.4.13, 4.0.10, 4.1.0, the 4.1.0 frozen-string oracle
  and both native targets with the unchanged Spinel pin (see
  [docs/results/2026-12-30-ruby-4.1-verification.md](results/2026-12-30-ruby-4.1-verification.md)).
- Live GitHub source-read authentication/pagination through the selector is
  not exercised here; this executable's source adapter is the configured
  `dan.snapshot/v1` observation file (the GitHub observation adapter is
  verified separately in `docs/github-source-adapter-v1.md`).
- Full scheduler/run-loop dispatch and Worker execution of admitted Work are
  outside this verification: the recorded intake runs checked admission and
  recorded queued Work only.
