# Adapter boundary notes — from the M0 native-api probe (issue #5)

Source of evidence: [docs/results/2026-12-19-native-api-probe.md](results/2026-12-19-native-api-probe.md)
and [experiments/native-api/](../experiments/native-api/). Toolchain:
Spinel `2026.11.29` / `355f03cb`, CRuby 3.4.13 / 4.0.10 / 4.1.0 (+4.1.0
frozen-string oracle). These notes record where each external dependency lives, what the
probe proved, and the boundaries Dan must keep. They are notes for the
implementing issues (#4, #13–#19), not a schema freeze.

## Verdict per capability

| Capability | Dependency choice | Native status | Boundary decision |
| --- | --- | --- | --- |
| YAML safe-data config | Dan's bounded pure-Ruby `YamlParser` (strict safe subset preserving the documented config grammar: block/flow collections, quoted/plain/tagged scalars, block scalars with YAML chomping/folding, comments and document markers; deliberately narrower than full Psych for multiline quoted scalars, directives and some flow forms) | verified | in-process adapter; duplicate keys, aliases, unsafe tags, multi-doc and bounds are owned by the parser |
| HTTPS/TLS + auth | bundled `net` + `openssl` (OS trust store) | verified on both targets | in-process GitHubSourceAdapter; dynamic-library policy must admit libssl/libcrypto |
| Canonical JSON + digest | bundled `json` + `digest` SHA256 | byte-parity verified | Core-side canonicalization as specced |
| File IO | `File`/`Dir`/`Digest::SHA256.file` | verified | adapter reads, tmp+rename for artifacts |
| Explicit-argv spawn | `Process.spawn` + `unsetenv_others` | verified | dan.rule/v1 host adapter in-process |
| Bounded pipes | `IO.pipe` + `IO.select` + `readpartial` | verified | per §7.1 caps |
| Deadlines | `CLOCK_MONOTONIC` + `waitpid(WNOHANG)` + TERM/KILL | verified | launcher-owned monotonic budget |
| Process-group cleanup | `pgroup: true` + `kill(-pgid)` | verified incl. grandchild | abort path reaps the group, then verifies |

## Boundary decisions

### 1. Custom-rule host: in-process adapter is viable; outer host is a named fallback, not built

All §7.1 primitives the `dan.rule/v1` external-process protocol needs are
proven under the pin on macOS arm64: literal argv, cleared-env allowlist,
bounded pipes, monotonic deadline, TERM→KILL escalation, group reaping.
The contingency the issue asks to keep — "if subprocess APIs fail, keep the
custom-rule process in a separate outer host adapter using the same
versioned protocol" — is resolved as a **defined but unbuilt boundary**:

- The protocol boundary (`dan.rule/v1` request/response over stdin/stdout)
  is identical either way; an outer host would change the transport
  (supervised socket/stdio pair), not the contract.
- Trigger conditions for building it: a target platform where spawn,
  pipes, group kill or deadline enforcement fails verification, or a
  deployment that needs isolation stronger than OS permissions.
- Nothing in v0.1 downgrades the custom-rule requirement or forks Core.

### 2. GitHub source: `net`/`openssl` packages, within recorded limits

- HTTP/1.1 only, no proxy support, no redirect following, no connection
  pooling, gzip bodies inflated whole after read. Dan's adapter must bound
  response size at read time and treat 3xx as explicit control flow.
- TLS verification is real (OS trust store; expired/self-signed fail
  closed — `OpenSSL::SSL::SSLError` on all legs). `*_cert_rejected`
  passes only on classes that prove verification rejected the
  certificate (`OpenSSL::SSL::SSLError`). A bare pre-response transport
  abort — `Errno::ECONNRESET`, observed on the oracle leg in the
  initial capture — proves fail-closed without proving verification and
  is recorded under `*_tls_abort`. A DNS or timeout failure satisfies
  neither check. Auth failure surfaces as observed 401.
- **Dynamic-library policy adjustment required**: a probe binary requiring
  `openssl` links `libssl.3.dylib` + `libcrypto.3.dylib` from
  `/opt/homebrew/opt/openssl@3` on macOS (ruby-mcp's gate allowed only
  `libSystem`). On Linux the equivalent is system `libssl.so`/`libcrypto.so`.
  This is a deliberate, recorded widening — the clean-runtime artifact test
  (#20) must carry an explicit rule for the OpenSSL pair rather than
  inheriting a libSystem-only allowlist.
- Caveat: on macOS the trust store and dylib come from the build host's
  Homebrew OpenSSL; a machine without `openssl@3` installed will not run an
  HTTPS-capable artifact — the clean-runtime check must assert it or
  vendoring becomes its own decision.

### 3. YAML config: bounded pure-Ruby parser subset (not Psych)

YAML decoding is implemented by Dan's own `Dan::Policy::YamlParser`
(`lib/dan/policy/yaml_parser.rb`), not Psych: the pinned Spinel compiler has
no usable psych node API, and Dan wants duplicate-key, alias, unsafe-tag,
multi-document and resource bounds enforced in one fail-closed parser. The
validator still owns schema-level checks, but the parser itself now rejects
duplicate mapping keys, aliases (`*`), non-standard/unsafe tags, multiple
documents (`---`/`...`), invalid UTF-8, control characters, tabs in block
indentation, malformed escapes (including UTF-16 surrogates) and
byte/depth/node bounds.

Supported grammar: block mappings/sequences, flow mappings/sequences
(including multi-line flow), plain/single-quoted/double-quoted scalars,
standard `!!` scalar/container tags, block scalars (`|`/`>` with clip/strip/
keep chomping and explicit indentation in either order), comments and
single-document markers.

Documented differences from the full Psych/Psych-safe_load decoder:

- Multiline quoted scalars, `%YAML`/`%TAG` directives, flow comments in
  some positions, and non-core tags are rejected rather than supported.
  Anchors are accepted as no-op properties (at most one anchor and one tag
  per node); aliases (`*a`) and merge keys (`<<`) are rejected.
- Block scalar content lines may start with a tab after the indentation
  spaces (YAML 1.2 treats the tab as content); Psych rejects such lines.
- Scalars resolve through a strict core-schema subset: only `null`/`~`,
  `true`/`false`, and decimal int/float shapes (no octal, sexagesimal, `.inf`,
  `.nan`, timestamps); everything else stays a string.
- Plain scalars follow YAML 1.1/Psych rules for indicators, colon mapping
  separators and flow punctuation: block-context plain scalars keep `,`, `]`
  and `}` as text while flow collections terminate on them, and a plain
  flow-mapping key requires whitespace/flow indicator after `:` (quoted keys
  allow JSON-style `"k":v`).
- Folded block scalars fold normal text lines, preserve newlines around
  blank and more-indented lines, and keep leading blank lines; chomping
  matches YAML clip/strip/keep.
- Error taxonomy is Dan's own `Dan::Schema::Error` with stable violation
  codes (`invalid YAML`, `duplicate mapping key`, `unsafe YAML tag`,
  `expected exactly one YAML document`, `exceeds YAML node bound`, ...),
  not `Psych::SyntaxError`.
- JSON config uses the sibling bounded `JsonParser` with duplicate-key
  rejection and the same strict scalar/escape handling.

### 4. Environment allowlist semantics (spawn)

`spawn(env, unsetenv_others: true)` bounds the child environment on both
runtimes — the parent-side `DAN_SECRET_MARKER` never reached the child.
Observed OS injection to tolerate, not fight: CRuby children on macOS see
`__CF_USER_TEXT_ENCODING`; the native child did not. The adapter should
assert "no unexpected keys" with an explicit OS-injection allowlist, not
exact-equality.

### 5. Blocked / degraded API surfaces under pin 355f03cb

| Surface | Status | Action |
| --- | --- | --- |
| R01 `Set#select` dispatch shape | known defect on this pin (ruby-mcp M0 record; fixed upstream at 22e95820) | all Dan code avoids the shape until a reviewed pin bump — recorded here so a probe failure is never misdiagnosed |
| `Integer(EXPR || "default")` inline | COMPILE-FAIL (codegen emits `sp_String*` for `const char*`) | two-step form compiles; note for adapter authors, not a semantic gap |
| TERM during child startup | can land before `trap` registers (observed flake) | handshake (READY/ARMED) before deadline accounting, or accept early-TERM death — both verified patterns |

### 6. Toolchain manifest note

`toolchain.json` records `spinel.source.repository` as
`https://github.com/matz/spinel`, the upstream the ruby-mcp build recipe
uses and the repository the pinned commit is fetched and built from. The
manifest should also gain a `probes`/`native-api` section if the probe
set is to be re-run against future pins: exact probe list, legs, and the
`run_probes.sh` contract. That part is described here for the manifest
owner rather than edited under this issue.

## NOT RUN / open evidence

- Real GitHub API semantics (pagination, rate-limit headers, secondary
  lookups): out of this probe's scope — #13.
- Taisan launcher spawn of a real Dan binary: #18/#19.
- CRuby matrix on Linux: not run — the Linux leg exists to prove native
  parity; CRuby compatibility is a CI-matrix concern (#2's workflow), and
  the VPS's distro Ruby (3.2.3) is below Dan's minimum series.
