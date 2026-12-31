# Dan v0.1.2 release notes

Status: **v0.1.2 release notes.**

Dan v0.1.2 is the optional MCP `aot_mcp` migration and release-engineering
release. It preserves the v0.1.0/v0.1.1 `dan.*/v1` contracts, CLI grammar,
Taisan Selector Protocol v1 and selection semantics. The v0.1.1 and v0.1.0
release notes, pins, artifacts and historical evidence are preserved
unchanged in
[docs/release-notes-v0.1.1.md](release-notes-v0.1.1.md),
[docs/release-notes-v0.1.0.md](release-notes-v0.1.0.md),
[docs/release-v0.1.1.md](https://github.com/ttbc-dev/dan/blob/main/docs/release-v0.1.1.md),
[docs/distribution-v0.1.1.md](https://github.com/ttbc-dev/dan/blob/main/docs/distribution-v0.1.1.md),
[docs/release-v0.1.md](https://github.com/ttbc-dev/dan/blob/main/docs/release-v0.1.md)
and
[docs/distribution-v0.1.md](https://github.com/ttbc-dev/dan/blob/main/docs/distribution-v0.1.md).

Release checklist and verification plan:
[docs/release-v0.1.2.md](https://github.com/ttbc-dev/dan/blob/main/docs/release-v0.1.2.md).
Distribution procedure:
[docs/distribution-v0.1.2.md](https://github.com/ttbc-dev/dan/blob/main/docs/distribution-v0.1.2.md).
Automated release-candidate workflow and operator commands:
[docs/release-candidate.md](https://github.com/ttbc-dev/dan/blob/main/docs/release-candidate.md).
Optional MCP migration evidence:
[docs/results/2026-12-31-aot-mcp-migration.md](https://github.com/ttbc-dev/dan/blob/main/docs/results/2026-12-31-aot-mcp-migration.md).

## Distribution artifacts

The v0.1.2 release consists of these files, built from the committed release
source tree with the committed Spinel pin:

- `dan-0.1.2.gem` — Ruby gem for local installation with CRuby 3.4.x/4.0.x/4.1.x
  (no runtime gem dependencies; no RubyGems.org publication).
- `dan-v0.1.2-macos-arm64.tar.gz` — standalone macOS arm64 native bundle
  (no Ruby runtime required).
- `dan-v0.1.2-linux-x86_64.tar.gz` — standalone Linux x86-64 native bundle
  (no Ruby runtime required).
- `SHA256SUMS` — checksums of the three distribution artifacts above.
- GitHub-generated source archive — created from the `v0.1.2` tag.

Artifact sizes, SHA256 values and the verification log index are recorded in
the non-shipped release checklist and the byte-bound publication approval
package.

## User-facing changes

- **Optional MCP consumer migrated to `aot_mcp` v0.1.1.** Dan now consumes the
  renamed upstream project `ttbc-dev/aot_mcp` (require path `aot_mcp`,
  namespace `AotMCP`) instead of the historical pre-rename `ruby-mcp` names
  (#99). The pinned commit is
  `3298425be4127a0bd43b8f968291064de041306c`, which matches upstream tag
  `v0.1.1`. Upstream `aot_mcp` v0.1.1 is published as a GitHub Release and as
  the `aot_mcp` `0.1.1` gem on RubyGems.org; those two publication channels
  are recorded separately in `docs/pins/aot-mcp.json`, and Dan's pin is
  unchanged.
- **Optional compatibility boundary preserved.** `dan`, `dan-selector` and
  `require "dan"` remain independent of `aot_mcp`. Only the optional
  `exe/dan-mcp` entry point loads the library, and when it is absent it exits
  fail-closed with an explicit optional-dependency message. The unrelated
  published `ruby_mcp` gem is never imported, and upstream ships no legacy
  `RubyMCP` alias or `ruby_mcp` require shim. Historical pre-rename pins,
  release notes and evidence are not rewritten.
- **Existing product contracts unchanged.** The CLI grammar, frozen
  `dan.*/v1` schemas, selection semantics, Taisan Selector Protocol v1 and
  selector sidecar bytes remain compatible with v0.1.0/v0.1.1. Version
  `0.1.2` appears in `dan version` and in selection-record
  `selector.core_version`. No runtime gem dependency is added.
- **Optional MCP verification boundary.** The optional CRuby stdio contract is
  verified against the pinned `aot_mcp` commit on CRuby 3.4.13, 4.0.10, 4.1.0
  and the 4.1.0 frozen-string-literal oracle. The optional native MCP artifact
  remains **NOT RUN** and is not claimed as supported.

## Release engineering changes

- **GitHub Actions release-candidate workflow (#100).** The new
  `release-candidate.yml` workflow is manually dispatched only
  (`workflow_dispatch`), defaults to `mode=dry-run`, requires exact version,
  `v<version>` tag and a reviewed full 40-hex source commit, and builds,
  verifies and stages the exact four release bytes without creating any tag,
  release or asset. Its `release-draft` mode is the only write-capable job,
  runs in the protected `release` environment, requires the exact
  `authorize-release <tag> <source_commit> <approval_digest>` authorization
  bound to existing staged bytes, and creates only an annotated tag and a
  draft release. Final publication remains a separate manual maintainer step.
- **Automated build, smoke and parity verification.** Preflight validates
  exact inputs, source tree cleanliness, committed `toolchain.json` and Spinel
  pin, main ancestry and tag/release conflicts. Dry-run builds the gem and both
  native targets, runs CRuby regression on every matrix version plus the
  frozen-string-literal oracle, clean-install gem smoke for each supported
  CRuby leg, clean-runtime native smoke on macOS arm64 and Linux x86-64, and
  CRuby/native canonical parity. Read-only build and verification jobs have no
  release write permission, actions are pinned to full commit SHAs, and
  checkouts use `persist-credentials: false`.
- **Byte-bound publication approval.** Dry-run writes an approval package
  binding source commit/tree, staging run and attempt, exact artifact sizes
  and SHA256 values, verification results, NOT RUN boundaries and the
  `approval_digest`. `release-draft` fails closed on missing or mismatched
  authorization, non-publication-eligible staging, stale or missing staging
  artifacts, changed source/toolchain/release notes, existing tags or
  releases, or mismatched draft assets. Publication approval is therefore
  bound to exact artifact bytes rather than a version label.
- **Release credential isolation hardening (#101).** Workflow credentials are
  never repository secrets. The ephemeral `github.token` is step-scoped and
  passed to the live observation path on stdin, never in argv, environment
  variables, logs or evidence. Code under test reads the one-line credential
  before sourcing helper scripts or launching any subprocess, keeps it in a
  non-exported variable and detaches the credential-bearing stdin. Non-target
  subprocesses do not inherit credential-bearing stdin; they use
  `DEVNULL`/closed stdin or an explicit credential-free staged fixture input
  (for example the selector request file staged for smoke). Only the
  designated GitHub observation driver and the trusted post-observation token
  scanner receive the credential via stdin, and both scripts unset
  `GH_TOKEN`/`GITHUB_TOKEN` at startup. The trusted provenance helper executed
  in the same shell is inside the credential-isolation trust boundary. This
  is a credential-propagation control, not a sandbox for arbitrary untrusted
  code.

## Verification summary

### Completed change verification (merged work evidence)

- #99 optional MCP migration: CRuby adapter/stdio integration PASS on CRuby
  3.4.13, 4.0.10, 4.1.0 and the 4.1.0 frozen-string-literal oracle with the
  pinned public `aot_mcp` commit; missing-library and unrelated-`ruby_mcp`
  isolation verified; native MCP NOT RUN. Evidence:
  [docs/results/2026-12-31-aot-mcp-migration.md](https://github.com/ttbc-dev/dan/blob/main/docs/results/2026-12-31-aot-mcp-migration.md).
- #100 automated release-candidate workflow and #101 credential-isolation
  hardening: workflow contract tests, release-candidate staging/authorization
  tests, release credential-isolation tests and release preparation/packaging/
  licensing tests PASS. Required CI on the merged `main` base commit
  `252164bd53df5c52651b0cd7f9430facbb7cecf7` PASS on all four required jobs:
  CRuby 3.4.13, 4.0.10, 4.1.0 and the frozen-string-literal oracle.

### Final release-candidate verification (recorded separately)

The final v0.1.2 candidate gate runs the mandatory matrix against artifacts
built from the final merged release commit through the strict release-candidate
dry-run, records the byte-bound approval package, and obtains maintainer
approval before any tag or release. Those results are recorded in the
non-shipped release checklist, release tracking Issue and publication approval
package; this document does not claim or substitute for those final candidate
results. NOT RUN, PARTIAL or SKIPPED is never reported as PASS.

## Compatibility and distribution

- Supported CRuby series: `3.4.x`, `4.0.x`, `4.1.x` (verified patch pins
  `3.4.13`, `4.0.10`, `4.1.0`; exact pins in `toolchain.json` and CI).
- Native targets: `macos-arm64` and `linux-x86_64`; the committed Spinel pin
  remains tag `2026.11.29`, commit
  `355f03cb3c2b2fa2ce345dce8986419a0e8b815d`.
- Frozen `dan.*/v1` schemas, CLI grammar, Taisan Selector Protocol v1 and
  selection semantics are unchanged from v0.1.0/v0.1.1.
- Native-first installation from GitHub Release assets and local installation
  of the downloaded `dan-0.1.2.gem` remain the supported distribution methods;
  no RubyGems.org publication is performed.
- License: original Dan code and documentation remain **MIT OR Apache-2.0**.

## Known limitations

- Single-issue candidates only; no grouping, planning, execution queues,
  retries, fairness, weighted scoring, issue creation, PR triage or LLM
  fallback.
- Read-only GitHub observation only. Failure/rate-limit paths remain covered
  by recorded fixtures/transport tests; live dependency verification evidence
  remains historical and is not rewritten for this release.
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
- Linux x86-64 native Taisan launcher/admission E2E remains NOT RUN from
  historical evidence; native wire/sidecar parity is verified.
- The protected `release` GitHub Actions environment must be configured by the
  maintainer before `release-draft`; dry-run does not require write access.
- RubyGems.org publication, new native targets and product feature changes
  are out of scope for the v0.1.2 release gate.
