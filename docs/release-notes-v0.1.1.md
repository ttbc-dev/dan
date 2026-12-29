# Dan v0.1.1 release notes (prepared — unreleased)

Status: **prepared for v0.1.1; not tagged or released.** Publication, tag
creation and GitHub Release approval remain separate maintainer decisions.
The published release is still
[v0.1.0](https://github.com/ttbc-dev/dan/releases/tag/v0.1.0); its release
notes, candidate evidence, artifacts and provenance are preserved unchanged in
[docs/release-notes-v0.1.0.md](release-notes-v0.1.0.md),
[docs/release-v0.1.md](release-v0.1.md) and
[docs/results/2026-12-29-v0.1.0-release-candidate.md](results/2026-12-29-v0.1.0-release-candidate.md).

Issue: #72 — Support Ruby 4.1 and migrate the primary CRuby development
runtime. Full verification record:
[docs/results/2026-12-30-ruby-4.1-verification.md](results/2026-12-30-ruby-4.1-verification.md)
and machine-readable pin
[docs/pins/ruby-4.1-verification.json](pins/ruby-4.1-verification.json).

## What changes

- **CRuby 4.1 support.** CRuby `4.1.0` is added to the required compatibility
  matrix and becomes the primary development runtime and the
  frozen-string-literal semantic oracle. CRuby `3.4.13` and `4.0.10` remain in
  the required matrix; the minimum supported series stays 3.4.
- **Gem requirement.** `dan.gemspec` now declares
  `required_ruby_version = ">= 3.4", "< 4.2"` after CRuby 4.1 validation
  passed. There are still no runtime gem dependencies.
- **Shared source.** No CRuby 4.1-only language or library feature is used in
  `lib/`, `exe/`, fixtures or shipped contracts. Ruby 4.1 upstream changes
  affecting Dan's subset and standard libraries (frozen `Regexp`,
  `Symbol#to_s` returning a frozen string, removal of `ObjectSpace._id2ref`,
  bundled-gem changes, `require "net/http"` no longer loading `resolv`, and
  RubyGems/Bundler 4.1) were reviewed and recorded in the evidence; none
  required a product-code regression fix or assertion relaxation.
- **Optional MCP.** The optional `dan-mcp` adapter was verified on CRuby 4.1.0
  (and 3.4.13/4.0.10 plus the 4.1.0 frozen oracle) with the publicly
  obtainable pinned `ruby-mcp` commit
  `aa67105321418a8180ac6aa0b7017a6b92cb3c18`, aligning with the parallel
  ruby-mcp #103 migration. The optional native MCP artifact remains **NOT
  RUN** with the pinned Spinel compiler and is not claimed as supported.
- **Unchanged Spinel pin.** The verified Spinel compiler pin stays tag
  `2026.11.29`, commit
  `355f03cb3c2b2fa2ce345dce8986419a0e8b815d` (macOS arm64 /
  Linux x86-64 binary hashes unchanged). The same shared source was rebuilt
  and compared across CRuby 3.4.13, 4.0.10, 4.1.0, the 4.1.0
  frozen-string-literal oracle and both native targets; canonical selection
  records, replay, dependency resolution, custom-rule handling, GitHub
  observation and Taisan selector wire/sidecar bytes matched.

## Verification summary

- Full product suite: PASS on CRuby `3.4.13`, `4.0.10`, `4.1.0` and
  `4.1.0` + `RUBYOPT=--enable-frozen-string-literal`, with the pinned public
  `ruby-mcp` revision on the load path. No assertions were relaxed. CI job
  names are `test (CRuby 3.4.13)`, `test (CRuby 4.0.10)`,
  `test (CRuby 4.1.0)` and the version-independent
  `oracle (frozen-string-literal)` (runtime pin `4.1.0`).
- Native build/parity with the unchanged Spinel pin: PASS on macOS arm64 and
  Linux x86-64, byte-identical canonical files across all six legs.
- Gem build/install and clean-environment smoke: PASS under CRuby 3.4.13,
  4.0.10 and 4.1.0.
- Native distribution smoke with no Ruby runtime dependency: PASS on both
  macOS arm64 and Linux x86-64.
- NOT RUN: optional native MCP artifact, other native OS/architecture
  targets, live Taisan launcher/admission E2E rerun for this issue, and
  v0.1.1 tag/release/publication.

## Compatibility

- Supported CRuby series: `3.4.x`, `4.0.x`, `4.1.x` (verified patch pins
  `3.4.13`, `4.0.10`, `4.1.0`; exact pins in `toolchain.json` and CI).
- Native targets remain `macos-arm64` and `linux-x86_64`.
- Frozen `dan.*/v1` schemas, CLI grammar, Taisan Selector Protocol v1 and
  selection semantics are unchanged from v0.1.0.
