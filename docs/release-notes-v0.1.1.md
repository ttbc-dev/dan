# Dan v0.1.1 release notes

Status: **v0.1.1 release notes.**

Dan v0.1.1 is the CRuby 4.1 support and maintenance release. It preserves the
v0.1.0 `dan.*/v1` contracts, CLI grammar, Taisan Selector Protocol v1 and
selection semantics. The v0.1.0 release notes, pins, artifacts and historical
evidence are preserved unchanged in
[docs/release-notes-v0.1.0.md](release-notes-v0.1.0.md),
[docs/release-v0.1.md](https://github.com/ttbc-dev/dan/blob/main/docs/release-v0.1.md),
[docs/distribution-v0.1.md](https://github.com/ttbc-dev/dan/blob/main/docs/distribution-v0.1.md)
and
[docs/results/2026-12-29-v0.1.0-release-candidate.md](https://github.com/ttbc-dev/dan/blob/main/docs/results/2026-12-29-v0.1.0-release-candidate.md).

Release checklist and verification plan:
[docs/release-v0.1.1.md](https://github.com/ttbc-dev/dan/blob/main/docs/release-v0.1.1.md).
Distribution procedure:
[docs/distribution-v0.1.1.md](https://github.com/ttbc-dev/dan/blob/main/docs/distribution-v0.1.1.md).
CRuby 4.1 migration evidence:
[docs/results/2026-12-30-ruby-4.1-verification.md](https://github.com/ttbc-dev/dan/blob/main/docs/results/2026-12-30-ruby-4.1-verification.md)
and
[docs/pins/ruby-4.1-verification.json](https://github.com/ttbc-dev/dan/blob/main/docs/pins/ruby-4.1-verification.json).

## Distribution artifacts

The v0.1.1 release consists of these files, built from the committed release
source tree with the committed Spinel pin:

- `dan-0.1.1.gem` — Ruby gem for local installation with CRuby 3.4.x/4.0.x/4.1.x
  (no runtime gem dependencies; no RubyGems.org publication).
- `dan-v0.1.1-macos-arm64.tar.gz` — standalone macOS arm64 native bundle
  (no Ruby runtime required).
- `dan-v0.1.1-linux-x86_64.tar.gz` — standalone Linux x86-64 native bundle
  (no Ruby runtime required).
- `SHA256SUMS` — checksums of the three distribution artifacts above.
- GitHub-generated source archive — created from the `v0.1.1` tag.

Artifact sizes, SHA256 values and the verification log index are recorded in
the non-shipped release checklist and publication approval record.

## What changes in v0.1.1

- **CRuby 4.1 support.** CRuby `4.1.0` is added to the required compatibility
  matrix and becomes the primary development runtime and the
  frozen-string-literal semantic oracle. CRuby `3.4.13` and `4.0.10` remain in
  the required matrix; the minimum supported series stays 3.4 (#72 / PR #79).
- **Gem requirement.** `dan.gemspec` declares
  `required_ruby_version = ">= 3.4", "< 4.2"`. There are still no runtime gem
  dependencies.
- **Shared source.** No CRuby 4.1-only language or library feature is used in
  `lib/`, `exe/`, fixtures or shipped contracts. Ruby 4.1 upstream changes
  affecting Dan's subset and standard libraries (frozen `Regexp`,
  `Symbol#to_s` returning a frozen string, removal of `ObjectSpace._id2ref`,
  bundled-gem changes, `require "net/http"` no longer loading `resolv`, and
  RubyGems/Bundler 4.1) were reviewed; none required a product-code regression
  fix or assertion relaxation.
- **Stable required-check name.** The frozen-string-literal oracle check name
  is `oracle (frozen-string-literal)` independent of the Ruby patch pin, so
  branch protection required checks stay stable across runtime upgrades
  (#72 / PR #79).
- **GitHub Actions maintenance.** `actions/checkout` is pinned to reviewed
  v7.0.1 for the Node.js 24 runtime (#76 / PR #80). `ruby/setup-ruby` uses
  the release pin that provides stable CRuby 4.1.0 (#72/#90 / PR #94).
- **Advisory Spinel upstream compatibility.** A scheduled/manual workflow
  verifies Dan native compatibility against Spinel upstream `master` and
  stable releases without changing the committed compiler pin (#78 / PR #89),
  and its first GitHub-hosted run was verified (#90 / PR #94). This lane is
  advisory and not a v0.1.1 release gate.
- **Optional MCP.** The optional `dan-mcp` adapter was verified on CRuby 4.1.0
  (and 3.4.13/4.0.10 plus the 4.1.0 frozen oracle) with the publicly
  obtainable pinned `ruby-mcp` commit
  `aa67105321418a8180ac6aa0b7017a6b92cb3c18`. The optional native MCP
  artifact remains **NOT RUN** with the pinned Spinel compiler and is not
  claimed as supported.
- **Unchanged Spinel pin.** The verified Spinel compiler pin stays tag
  `2026.11.29`, commit
  `355f03cb3c2b2fa2ce345dce8986419a0e8b815d` (macOS arm64 /
  Linux x86-64 binary hashes unchanged). The same shared source was rebuilt
  and compared across CRuby 3.4.13, 4.0.10, 4.1.0, the 4.1.0
  frozen-string-literal oracle and both native targets; canonical selection
  records, replay, dependency resolution, custom-rule handling, GitHub
  observation and Taisan selector wire/sidecar bytes matched.

## Verification summary

### Completed change verification (merged work evidence)

- CRuby 4.1 migration evidence (#72): full product suite **PASS** on CRuby
  `3.4.13`, `4.0.10`, `4.1.0` and `4.1.0` + `RUBYOPT=--enable-frozen-string-literal`
  with the pinned public `ruby-mcp` revision on the load path (732 runs /
  12753 assertions, 0 failures, 0 errors, 7 optional Taisan skips per leg). No
  assertions were relaxed. CI job names are `test (CRuby 3.4.13)`,
  `test (CRuby 4.0.10)`, `test (CRuby 4.1.0)` and the version-independent
  `oracle (frozen-string-literal)` (runtime pin `4.1.0`).
- Native build/parity with the unchanged Spinel pin (#72): **PASS** on macOS
  arm64 and Linux x86-64, byte-identical canonical files across all six legs
  (335 MATCH / 0 DIFF).
- First GitHub-hosted advisory upstream-compatibility observation (#90): PASS
  evidence is recorded in
  [docs/results/2026-12-30-upstream-compatibility-first-hosted.md](https://github.com/ttbc-dev/dan/blob/main/docs/results/2026-12-30-upstream-compatibility-first-hosted.md);
  the advisory lane is not a v0.1.1 release gate.

### Final release-candidate verification (recorded separately)

The final release-candidate gate runs the mandatory matrix against artifacts
built from the final release commit: full regression suites on all four
runtime legs, clean-install gem smoke on CRuby 3.4.13/4.0.10/4.1.0,
clean-runtime native smoke on macOS arm64 and Linux x86-64, CRuby/native
canonical parity, dynamic-library and package allowlists, provenance, SHA256
verification, and credential/secret scans. Those results are recorded in the
non-shipped release checklist, tracking Issue and publication approval
package; this document does not claim or substitute for those final
candidate results. NOT RUN, PARTIAL or SKIPPED is never reported as PASS.

## Compatibility and distribution

- Supported CRuby series: `3.4.x`, `4.0.x`, `4.1.x` (verified patch pins
  `3.4.13`, `4.0.10`, `4.1.0`; exact pins in `toolchain.json` and CI).
- Native targets: `macos-arm64` and `linux-x86_64`.
- Frozen `dan.*/v1` schemas, CLI grammar, Taisan Selector Protocol v1 and
  selection semantics are unchanged from v0.1.0. Version `0.1.1` appears in
  `dan version` and in selection-record `selector.core_version`.
- Native archives are built from the pinned Spinel compiler and remain
  dynamically linked to platform system libraries plus OpenSSL 3; verification
  drivers, compiled custom-rule fixtures, logs and internal evidence are not
  shipped in user archives.
- License: original Dan code and documentation remain **MIT OR Apache-2.0**.

## Known limitations

- Single-issue candidates only; no grouping, planning, execution queues,
  retries, fairness, weighted scoring, issue creation, PR triage or LLM
  fallback.
- Read-only GitHub observation only. Failure/rate-limit paths remain covered
  by recorded fixtures/transport tests; live dependency verification from
  v0.1.0 remains historical evidence and is not rewritten for this release.
- YAML configuration uses Dan's bounded safe-data parser subset, not Psych;
  JSON is an equivalent strict encoding.
- Custom rules are external processes, not a security sandbox. Native bundles
  do not ship Ruby; a custom rule supplies its own executable or runtime.
- Non-default `completed_state_reasons` are rejected fail-closed. Retained
  replay requires the inline snapshot payload and effective policy;
  custom-rule invocation facts are not retained and missing facts fail closed.
- Native artifacts are dynamically linked; a host without the admitted
  OpenSSL 3 libraries cannot run HTTPS-capable artifacts.
- Windows, Linux arm64, macOS x86-64 and other native targets remain NOT RUN.
- Optional native MCP artifact remains NOT RUN; MCP is verified only on CRuby
  legs.
- Linux x86-64 native Taisan launcher/admission E2E remains NOT RUN from the
  v0.1.0 historical evidence; native wire/sidecar parity is verified.
- Advisory Spinel upstream master/stable checks, #91–#93 verification
  infrastructure improvements, #82–#88 Taisan integration improvements, #95
  release automation and RubyGems.org publication are out of scope for the
  v0.1.1 release gate.
