# Custom Rule Host Contract v1

Status: **Frozen for v0.1 by the issue #15 PR** (technical-spec section 7.1,
D-03). This document fixes the bounded external custom-rule host adapter that
executes registered `dan.rule/v1` rule processes. The adapter is the explicit
IO boundary (`Dan::Adapters::RuleHost`); `Dan::Readiness::Engine` stays pure
and calls `rule_host.observe(request)`. The host is **not a security
sandbox**: a local user-authored executable still inherits ordinary OS
permissions.

## Registration

A custom rule is registered in `dan.config/v1` `repository_policy.custom_rules`:

```yaml
custom_rules:
  - id: custom/design-approved
    version: 1
    argv: ["/opt/rules/design-check", "--strict"]
    env_allowlist: ["RULES_HOME"]
    inputs: ["labels"]
    limits:
      max_request_bytes: 65536
      max_response_bytes: 65536
      max_wall_ms: 30000
      max_stderr_bytes: 8192
```

- `argv` is the exact argv vector; `argv[0]` must contain `/` (an explicit
  executable path — no implicit `PATH` search). The host rejects a
  registration whose argv is empty, non-string, contains a NUL byte
  (`Process.spawn` raises `ArgumentError` for one — it must fail at
  registration, not mid-exchange), or lacks `/`.
- `env_allowlist` lists variable **names** (never values). Every name must
  satisfy the `dan.config/v1` `envName` grammar
  (`^[A-Za-z_][A-Za-z0-9_]{0,127}$`) — a name outside it (leading digit,
  whitespace or control characters, `=`/NUL, over-length) is rejected at
  registration rather than making `ENV.key?` raise mid-exchange.
- `inputs` declares the auxiliary fact names the rule may receive; the Engine
  already sends only declared inputs.
- `limits` are the hard numeric bounds (schema: request/response 1–16,777,216
  bytes, wall 1–300,000 ms, stderr 1–1,048,576 bytes).

`RuleHost.new(registrations:, process: nil, deadline_monotonic: nil)`:

- `process` — optional Process-compatible collaborator; when `nil` the host
  uses the built-in `SystemProcess` wrapper (an instance object that calls
  `Process.spawn`/`waitpid2`/`kill`/`clock_gettime`, compilable by the pinned
  Spinel build). Tests inject their own collaborator.
- `registrations` — `Policy::CustomRule` values; indexed by `(id, version)`
  (a repeated `(id, version)` pair is rejected at construction).
  Every registration boundary is an exact-class contract: the registration
  is a plain `Policy::CustomRule`, `argv` / `env_allowlist` / `inputs` are
  plain `Array`s of plain `String`s, `limits` is a plain `Policy::RuleLimits`,
  `id` is a plain `String` and `version` a plain `Integer` inside
  `1..4294967295` — the range `dan.rule/v1` `ruleRef` and
  `dan.selection-record/v1` `externalExecution` both require. String and
  out-of-range versions are rejected at construction. The `limits` members
  are plain `Integer`s inside the schema ranges above, and every stored
  string must decode as UTF-8 (stored strings flow into canonical-JSON
  digests and spawn arguments, where undecodable bytes would fail
  mid-exchange).
  Validation is singleton-method-proof: ancestry is checked through
  `Module#===` (the real class chain, which a planted `instance_of?` /
  `is_a?` cannot lie to) plus `instance_of?` for the exact-class contract,
  every member is read exactly once and rebuilt as a private plain value
  (`String.new` content copies, `[*x]` element splats, fresh `RuleLimits` /
  `CustomRule` instances), and every content check (NUL bytes, `/`,
  env-name shape, UTF-8, numeric ranges) runs on the stored copies. An
  overridden member reader or container/scalar method (`all?`/`map`/`[]`/
  `eql?`/`hash`/`coerce`/`<=`/`frozen?`/`include?`/`match?`/`dup`/`to_str`)
  on the caller's objects therefore cannot desync validated data from the
  data the host keeps. `instance_of?` rejects honest subclasses outright;
  a subclass that lies about `instance_of?` can pass the gate, but it
  changes nothing the host keeps — only its private normalized copies
  are stored, so the exact-class contract holds for what is validated
  and stored rather than for what the caller handed over.
- `process` — collaborator exposing `spawn` / `kill` / `waitpid2` /
  `clock_gettime` (default `Process`; injectable for failure-path tests).
- `deadline_monotonic` — optional absolute `CLOCK_MONOTONIC` deadline in
  seconds that nests the per-rule `max_wall_ms` inside an outer invocation
  budget (e.g. the Taisan `deadline_unix_ms` converted by the selector
  executable).

A host instance holds only immutable registration data; each `observe` call
owns its pipes, child process group and buffers. v0.1 evaluates rules
sequentially (no fan-out).

## Exchange (frozen)

`observe(request)` performs one bounded exchange:

1. **Lookup**: the registration is found by `request["rule"]` id/version. An
   unknown request shape or unregistered rule returns `Observation(response:
   nil, external: nil)` → the Engine records UNKNOWN.
2. **Request bound**: the canonical-JSON byte size is measured against
   `limits.max_request_bytes` with `CanonicalJson.bounded_size` — an
   over-bound request fails *before* any serialization, so rejection costs
   O(limit), not O(request size) materialization. The bounded request is
   then serialized as UTF-8 JSON and rechecked; bytes over
   `limits.max_request_bytes` fail without spawning.
3. **Deadline**: the exchange deadline is a single absolute monotonic
   timestamp = `min(now + limits.max_wall_ms, deadline_monotonic)`,
   anchored at one clock read so no later read can stretch it past the
   outer deadline. A deadline already at/past now fails without spawning.
4. **Spawn**: `Process.spawn(env, [argv[0], argv[0]], *argv[1..], in:,
   out:, err:, pgroup: true, unsetenv_others: true, close_others: true)` —
   the `[program, argv0]` pair form guarantees direct `exec` without a shell
   even for a single-element argv. No shell, no `PATH` search, no fallback.
5. **Environment**: the child environment is cleared (`unsetenv_others`)
   plus the allowlisted names that exist in the parent environment. Frozen
   credential names (`GITHUB_TOKEN`, `GH_TOKEN`, `GITHUB_ENTERPRISE_TOKEN`,
   `GITLAB_TOKEN`, `CI_JOB_TOKEN`) and prefixes (`TAISAN_`, `DAN_SECRET`)
   are **never** forwarded even when allowlisted; they are recorded in
   `observation.env_denied`. The OS may still inject platform variables
   (e.g. `__CF_USER_TEXT_ENCODING` on macOS); Dan asserts the absence of
   its secrets and the presence of allowlisted variables, not exact
   environment equality.
6. **Multiplexed exchange**: the stdin write and the stdout/stderr drains
   run inside one deadline-bounded `IO.select` loop — nonblocking
   `write_nonblock`/`readpartial` on all three pipes interleaved until the
   request is fully written (stdin then gets EOF) and both outputs reach
   EOF. Interleaving is required for liveness: a rule that emits output
   while the request still exceeds pipe capacity would otherwise deadlock
   (parent blocked writing stdin, child blocked writing its output). A
   child that closes stdin early just ends the write leg. stdout over
   `limits.max_response_bytes` or stderr over `limits.max_stderr_bytes`
   aborts the exchange. Raw stderr is counted and discarded — never
   retained, forwarded or recorded (redaction by non-retention). The
   deadline bound applies to acceptance, not just waiting: a drain
   observed complete at or after the deadline is a timeout.
7. **Exit**: the child must exit normally with status 0 before the deadline.
   An exit first observed at or after the deadline is a timeout, not a
   clean exit. Nonzero exit, signal death, timeout or spawn error fails.
8. **Group cleanup**: the child runs in its own process group. On
   timeout/abort/oversize the group is killed with `TERM`, then `KILL` after
   the bounded grace (200 ms), and the child is reaped. Cleanup is verified
   by `kill(0, -pgid)` raising `ESRCH`. A clean exit with live process-group
   members (a forking rule) is never trusted: the remaining group is killed
   and the exchange fails. **Unverified cleanup** (group or child still
   present after `KILL` within the grace) fails the exchange.
9. **Response**: stdout must be exactly one UTF-8 JSON object; trailing
    data, BOM, non-JSON or non-object output fails. Schema and identity
    validation of the response stays in the Engine (`dan.rule/v1` response
    contract: `request_id`/`rule` echo, result algebra, bounded evidence);
    a mismatch yields UNKNOWN.

Every failure yields `Observation(response: nil, external: nil)`, so the
Engine records the rule UNKNOWN — never PASS, never SKIP, never a fallback.
A failure never marks an issue ineligible.

## External execution metadata (retained for replay)

On success the host returns the parsed response plus the
`dan.selection-record/v1` `externalExecution` metadata:

| Field | Value |
| --- | --- |
| `executable` | `{ "id": <registration id>, "version": <registration version> }` |
| `argv_digest` | SHA-256 canonical JSON digest of the registration argv with tag `dan.rule-argv/v1:` |
| `input_digest` | SHA-256 over `dan.rule-input/v1:` plus the exact UTF-8 request bytes sent |
| `response` | the parsed `dan.rule/v1` response object (the Engine verifies it is an exact — type-strict — echo of the validated response, the same echo contract as `request_id`/`rule`) |
| `observation` | deterministic metadata: `exit_status`, `stdout_bytes`, `stderr_bytes`, `env_denied` (sorted), `cleanup_verified` |

Observation metadata carries **no timing or volatile fields**, so replay and
the selection-record semantic digest stay stable for identical behavior.
Re-running external code is explicitly a new evaluation, not guaranteed
deterministic replay (spec section 7.1).

## Limits summary (v0.1)

| Limit | Source | Exceeded behavior |
| --- | --- | --- |
| request bytes | `limits.max_request_bytes` | fail before spawn |
| response bytes | `limits.max_response_bytes` | abort group, UNKNOWN |
| stderr bytes | `limits.max_stderr_bytes` | abort group, UNKNOWN |
| wall time | `min(limits.max_wall_ms, outer deadline remaining)` | abort group (TERM→KILL), UNKNOWN |
| kill grace | 200 ms constant | unverified cleanup → UNKNOWN |
| concurrency | one exchange per `observe` call; rules evaluated sequentially | n/a |

## Boundary guard

`test/test_bootstrap.rb` keeps process/ENV primitives confined to
`lib/dan/adapters/**`: `Process.spawn` and `ENV` are banned in Core files,
and shell invocation (`system`/`exec`/backticks/`IO.popen`/`Open3`/`fork`)
stays banned in every lib file. The `require "dan"` load pulls in no external
features (JSON/digest are lazy requires inside the adapter).

## Native status

The probed primitives (`Process.spawn` + `unsetenv_others`, bounded pipes,
`CLOCK_MONOTONIC` deadline, `pgroup` TERM→KILL cleanup, ESRCH verification)
are verified on CRuby 3.4.13 / 4.0.10 / 4.1.0 (including the 4.1.0 frozen-string oracle)
and on the pinned Spinel native artifacts for macOS arm64 and Linux x86-64
(clean-runtime slow/crashed/malformed/stubborn custom-rule legs) by
[docs/results/2026-12-26-native-artifacts.md](results/2026-12-26-native-artifacts.md).
The default `SystemProcess` collaborator is the explicit native-compilable
boundary wrapper; injected test collaborators remain supported.

## Fixtures

`test/fixtures/custom_rules/` — adversarial executables: working echo rule,
environment probe, hanging rule, TERM-ignoring rule, crash, malformed and
non-object output, wrong response identity, oversize stdout, stderr flood,
small stderr, an early-stderr rule that emits output before consuming the
request (the multiplexed-pump regression), and a forking rule leaving a
sleeping grandchild.
