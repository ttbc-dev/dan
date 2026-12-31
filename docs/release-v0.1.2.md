# Dan v0.1.2 — Release checklist and verification plan

Status: **PUBLISHED and post-publication verified (2026-12-31 UTC).**
Tag `v0.1.2` and GitHub Release `v0.1.2` are published as stable/latest; all
four approved artifacts were re-downloaded and verified against the approved
SHA256 values and GitHub API asset digests; publication approvals were
recorded on #103. This document is the v0.1.2 non-shipped release checklist and
evidence index for the automated release-candidate workflow introduced by
#100 and hardened by #101. The published v0.1.1 record in
[docs/release-v0.1.1.md](release-v0.1.1.md), the v0.1.1 distribution record in
[docs/distribution-v0.1.1.md](distribution-v0.1.1.md), the published v0.1.0
records, pins and all historical results/release notes remain unchanged.

Release notes: [docs/release-notes-v0.1.2.md](release-notes-v0.1.2.md).
Distribution procedure: [docs/distribution-v0.1.2.md](distribution-v0.1.2.md).
Automated release-candidate workflow, authorization and recovery:
[docs/release-candidate.md](release-candidate.md).
Publication and post-publication verification report:
[docs/results/2026-12-31-v0.1.2-publication.md](results/2026-12-31-v0.1.2-publication.md).

## Release identity and policy

| Item | Value |
| --- | --- |
| Version | `0.1.2` (`lib/dan/version.rb`, `dan.gemspec`) |
| Tag | Annotated tag `v0.1.2` on `ca45cf308f96d796733e6fb0b399c87ef764f081`; tag object `e94a55ced0b0f36fdf27b92778439196c9595be9` |
| Release ID | `505014319` |
| Published at | `2026-12-31T06:54:13Z` (stable, non-draft, non-prerelease, latest) |
| Release source commit | `ca45cf308f96d796733e6fb0b399c87ef764f081` (PR #102 merge; tree `779bce34085cecb9647560cc86bfb32dca6ab584`) |
| Preparation base | `main` at `252164bd53df5c52651b0cd7f9430facbb7cecf7` (PR #101 merge) |
| Approval digest | `3d03e49f1ab3c0b44c22fa5572395fecc41d61b5dec54121af588f6ec88ade56` |
| License | `MIT OR Apache-2.0` |
| Distribution | GitHub Release assets (no RubyGems.org publication) |
| Supported CRuby | `3.4.x` / `4.0.x` / `4.1.x` |
| Verified CRuby pins | `3.4.13`, `4.0.10`, `4.1.0`; oracle `4.1.0` + `--enable-frozen-string-literal` |
| Gem requirement | `>= 3.4, < 4.2`, no runtime gem dependencies |
| Native targets | `macos-arm64`, `linux-x86_64` |
| Spinel pin | tag `2026.11.29`, commit `355f03cb3c2b2fa2ce345dce8986419a0e8b815d` (unchanged) |
| Optional MCP pin | `aot_mcp` commit `3298425be4127a0bd43b8f968291064de041306c` (upstream v0.1.1, unchanged) |
| Release workflow | `.github/workflows/release-candidate.yml` (manual dispatch, dry-run default) |

## Release scope

Merged scope included in v0.1.2:

- #99 optional MCP consumer migration from historical `ruby-mcp` names to
  `aot_mcp` v0.1.1 (pin, URLs, optional compatibility lane), pinned commit
  unchanged and matching upstream tag `v0.1.1`.
- #100 verified release-candidate workflow with byte-bound draft release gate
  and exact authorization.
- #101 release smoke credential-isolation hardening and post-publication
  operator procedure corrections.
- #102 v0.1.2 version, documentation, release checklist, distribution
  procedure and release-tool `EXPECTED_DIGESTS` preparation.

Unchanged product contracts: CLI grammar, frozen `dan.*/v1` schemas, selection
semantics, Taisan Selector Protocol v1, optional MCP contract and CRuby
compatibility bounds. The Spinel compiler pin is not updated.

Out of scope / non-blocking: RubyGems.org publication, new product features,
optional native MCP artifact expansion, new native targets, live Taisan
launcher/admission E2E rerun, Spinel pin update, unnecessary `aot_mcp` pin
update, changes to existing releases/historical evidence and further release
automation refactoring.

## Release preparation and automated release checklist

- [x] Phase A verified merged main `252164b`, required main CI four jobs PASS,
  branch-protection required checks matching CI, no open release blocker, no
  existing `v0.1.2` tag/release and unchanged v0.1.0/v0.1.1 tags/releases/assets.
- [x] `aot_mcp` pin commit matches upstream official tag `v0.1.1`; repository
  URL, require path and namespace are consistent; current docs record the
  separate GitHub Release and RubyGems.org publication status; historical
  evidence is unchanged; pin was not changed.
- [x] Release environment named `release` configured and verified: required reviewer
  `shimpeiws`, `prevent_self_review: false`, deployment branches `main` only,
  no deployment tags, `can_admins_bypass: false`, wait timer 0, 0 secrets,
  0 variables.
- [x] `Dan::VERSION` updated to `0.1.2`; gemspec version derives from it;
  gem allowlist includes `docs/release-notes-v0.1.2.md` and excludes tests,
  experiments, internal results/pins and release/distribution working docs.
- [x] README, release notes, usage guide and native user contract updated for
  v0.1.2 while keeping the frozen product contracts and historical docs
  unchanged.
- [x] `docs/release-notes-v0.1.2.md` separates user-facing changes from
  release-engineering changes and does not claim unpublished v0.1.2 was
  published at preparation time.
- [x] Release tooling version configuration reviewed:
  `smoke_distribution.py` `EXPECTED_DIGESTS` adds the v0.1.2 digest derived
  from the canonical clean-start selection record with the existing semantics;
  explicit `--expected-github-pin` verification pin semantics remain
  unchanged; v0.1.0/v0.1.1 expected digests and distribution pins are
  unchanged.
- [x] #101 documentation clarifications recorded: non-target subprocesses do
  not inherit credential-bearing stdin; explicit credential-free staged
  fixture stdin (selector request) is allowed; the same-shell trusted
  provenance helper is inside the credential-isolation trust boundary; the
  mechanism is not a sandbox for arbitrary untrusted code.
- [x] Release preparation regression tests cover version/packaging/licensing,
  docs and release-state neutrality, `EXPECTED_DIGESTS` derivation, `aot_mcp`
  publication records and credential-isolation documentation scope.
- [x] Release preparation PR #102 merged at
  `ca45cf308f96d796733e6fb0b399c87ef764f081`; PR CI run `52914036624` and
  post-merge main CI run `52914825179` PASS on all four required jobs.
- [x] Strict dry-run run `52915263090` (attempt 1) PASS; approval package
  `publication_eligible: true`, `approval_digest`
  `3d03e49f1ab3c0b44c22fa5572395fecc41d61b5dec54121af588f6ec88ade56`;
  `verify-staging --require-publication-eligible` PASS.
- [x] Gate 1 maintainer approval recorded on #103 (comment `8246709690`)
  with exact authorization string bound to source commit and approval digest.
- [x] Authorized release-draft run `52917807881` (attempt 1) PASS in protected
  `release` environment; annotated tag and draft Release `505014319` created;
  `final_published: false`.
- [x] Gate 2 maintainer final publication approval recorded on #103 (comment
  `8246932518`); existing draft published stable/latest without recreating tag
  or replacing artifacts.
- [x] Post-publication artifact re-download, SHA256/API digest verification,
  `verify-release --expect published` PASS, published-artifact smoke PASS and
  historical release immutability checks PASS.

## Mandatory final candidate verification

Status values are `PENDING`, `PASS`, `FAIL` or `NOT RUN`; skipped/partial
checks are never reported as PASS.

### Build and distribution

- [x] PASS — Strict dry-run dispatched from `ref=main` with `version=0.1.2`,
  `tag=v0.1.2`, exact merged main 40-hex `source_commit`
  `ca45cf308f96d796733e6fb0b399c87ef764f081`, `mode=dry-run`,
  `candidate_override=false`; source commit equals the dispatched workflow
  commit and the checkout is clean (`source_dirty=0`) with committed
  toolchain/Spinel pin.
- [x] PASS — Exactly four candidate artifacts staged in
  `release-staging-52915263090-1`:
  `dan-0.1.2.gem`, `dan-v0.1.2-macos-arm64.tar.gz`,
  `dan-v0.1.2-linux-x86_64.tar.gz`, `SHA256SUMS`.
- [x] PASS — Gem metadata verified: version 0.1.2, 97 contents, executables
  `dan`/`dan-mcp`/`dan-selector`, required Ruby bounds `>= 3.4, < 4.2`, no
  runtime gem dependencies, licensing and allowlist PASS.
- [x] PASS — Native archives built with the committed Spinel pin; package
  allowlists, fixed compile path, dynamic-library dependencies, source
  manifest (`71ce4f2b239e36a9d9ac5a46ef597b22f92713e67b29bffa6779138cc890e1ee`)
  and `PROVENANCE.json` verified; verification-only artifacts excluded.
- [x] PASS — Approval package records exact source commit/tree, staging run
  `52915263090`/attempt 1, input artifact IDs/retention, provenance,
  verification results, NOT RUN boundaries and `approval_digest`;
  `verify-staging --require-publication-eligible` PASS.

### CRuby regression

- [x] PASS — Workflow CRuby regression on CRuby `3.4.13`, `4.0.10`, `4.1.0`
  and the `4.1.0` frozen-string-literal oracle: `777 runs, 14414 assertions,
  0 failures, 0 errors, 12 skips` each. Skips are optional/non-blocking
  surfaces (Taisan without `TAISAN_BIN`, optional MCP stdio without
  `AOT_MCP_LIB`), not PASS.
- [x] PASS (separate optional surface) — CRuby MCP adapter/stdio integration
  against exact `aot_mcp` v0.1.1 pin `3298425...` on CRuby 3.4.13/4.0.10/4.1.0:
  `19 runs, 518 assertions, 0 failures, 0 errors, 0 skips` each; legacy
  `ruby-mcp` namespace dependency absent; optional native MCP remains NOT RUN.

### Gem distribution smoke (each of CRuby 3.4.13, 4.0.10, 4.1.0)

- [x] PASS — Clean-install gem smoke PASS on all three CRuby legs: 57 checks
  passed / 0 failed each. Covers version/help, configuration validation,
  selection/explain/replay, custom rules, GitHub read-only observation, Taisan
  selector contract, gem metadata/Ruby bounds, package contents/licensing and
  optional `aot_mcp` dependency boundary.

### Native distribution smoke (macos-arm64 and linux-x86_64)

- [x] PASS — Native clean-runtime smoke PASS on both targets:
  - `macos-arm64`: 45 checks passed / 0 failed (`--mask-ruby` via
    `sandbox-exec`).
  - `linux-x86_64`: 44 checks passed / 0 failed; GitHub-hosted Ubuntu 24.04
    uses `env -i`, no Ruby/gem linkage and runtime-dependency checks instead
    of `--mask-ruby` (unprivileged bubblewrap user namespace unavailable).
  - CRuby/native canonical parity: 67 comparisons / 0 diffs on both targets.

### Security and integrity

- [x] PASS — Credential/token scan of artifacts and verification logs: zero
  hits, no leaked token; credential-isolation behavior verified.
- [x] PASS — No internal verification driver, compiled custom-rule fixture,
  build log or evidence file in user artifacts.
- [x] PASS — Public CI required checks match `test (CRuby 3.4.13)`,
  `test (CRuby 4.0.10)`, `test (CRuby 4.1.0)` and
  `oracle (frozen-string-literal)`, and repository security settings were not
  weakened.
- [x] PASS — v0.1.0 and v0.1.1 tags, GitHub Release assets, pins and
  historical evidence unchanged.

### Candidate record

| Item | Value |
| --- | --- |
| Final source commit (packaged = tag target) | `ca45cf308f96d796733e6fb0b399c87ef764f081` (PR #102 merge on `main`) |
| Final source tree | `779bce34085cecb9647560cc86bfb32dca6ab584` |
| Source manifest SHA256 | `71ce4f2b239e36a9d9ac5a46ef597b22f92713e67b29bffa6779138cc890e1ee` |
| Toolchain SHA256 | `b2694a5c0dbcc9ecff23adb11e3e80a41bf62f18ea058e00b71e9aabf5af5729` |
| Tag target commit | `ca45cf308f96d796733e6fb0b399c87ef764f081`; annotated tag object `e94a55ced0b0f36fdf27b92778439196c9595be9` |
| Candidate workflow run | `52915263090` / attempt 1 — `https://github.com/ttbc-dev/dan/actions/runs/52915263090` |
| Release-draft workflow run | `52917807881` / attempt 1 — `https://github.com/ttbc-dev/dan/actions/runs/52917807881` |
| Approval digest | `3d03e49f1ab3c0b44c22fa5572395fecc41d61b5dec54121af588f6ec88ade56` |
| `dan-0.1.2.gem` size/SHA256 | `257024` bytes / `49935428695a1a1ab5920013bbc7b219c229687ec0312453c8fb0a2fef13d3bc` |
| `dan-v0.1.2-macos-arm64.tar.gz` size/SHA256 | `5125932` bytes / `ccdc46a86af27441323f7c8787af44812becf5a786857155f5f6b1248859c117` |
| `dan-v0.1.2-linux-x86_64.tar.gz` size/SHA256 | `5349037` bytes / `6dc4fd43218c79d3475519bc59709bc8389453fb59abac995096f2f32b0e0e01` |
| `SHA256SUMS` size/SHA256 | `273` bytes / `53eaaf0cbed37ba72b10a67dfeeabacf3e75aaa163c48f5754e5a462058e8bff` |
| Artifact directory | `$HOME/releases/dan-v0.1.2/` |
| Verification evidence directory | `$HOME/releases/dan-v0.1.2-verification/` (committed summary: `docs/results/2026-12-31-v0.1.2-publication/`) |
| Verification result | **PASS** (all mandatory pre-publication checks and post-publication verification) |
| Published release | https://github.com/ttbc-dev/dan/releases/tag/v0.1.2 — published `2026-12-31T06:54:13Z`, stable, non-draft, latest |
| Post-publication verification | **PASS** — all 4 assets re-downloaded and SHA256/API-digest verified; gem/native smoke PASS; `dan --version`/`dan version` = `dan 0.1.2` |

## Publication record

Gate 1 and Gate 2 approvals were recorded by the maintainer on #103 for the
exact candidate bytes listed above. No artifact was rebuilt, replaced or
altered; the approved tag target
`ca45cf308f96d796733e6fb0b399c87ef764f081` was used.

- Annotated tag `v0.1.2` (tag object
  `e94a55ced0b0f36fdf27b92778439196c9595be9`) created at `ca45cf3`.
- GitHub Release `v0.1.2` (Release ID `505014319`) published stable/latest
  with exactly the four approved assets and the committed release notes; all
  four assets match the approved SHA256 values and GitHub API digests.
- Post-publication verification PASS: re-download verification, `dan --version`
  / `dan version` = `dan 0.1.2`, all five published-artifact smoke legs,
  README/release notes/links/license checks, public CI/security checks and
  v0.1.0/v0.1.1 immutability.
- Full report:
  [docs/results/2026-12-31-v0.1.2-publication.md](results/2026-12-31-v0.1.2-publication.md).
- RubyGems.org publication was not performed (out of scope).

## Evidence and NOT RUN log

- Historical v0.1.0/v0.1.1 release notes, pins, results and artifacts are
  unchanged.
- Optional MCP migration evidence:
  [docs/results/2026-12-31-aot-mcp-migration.md](results/2026-12-31-aot-mcp-migration.md).
- Candidate observation pin:
  [docs/pins/distribution-v0.1.2.json](pins/distribution-v0.1.2.json)
  (candidate observation 50 issues/36 dependencies; digest
  `e03ae0937a90a8f4925d554ec2e62bcdd247a240924b337e1dadfd4feb4f4351`).
- Post-publication observation summary: `postpub-live-observation-summary.json`
  under the committed publication evidence directory (51 issues/36
  dependencies; digest `da0121fd75683c38d9cb1d8bd31d84ab773ae3d0d71424db1e82fa733b7d7474`);
  drift explained by release tracking Issue #103 existing after candidate
  staging.
- Final candidate verification and publication approval package:
  [docs/results/2026-12-31-v0.1.2-publication.md](results/2026-12-31-v0.1.2-publication.md)
  and committed evidence summary under
  `docs/results/2026-12-31-v0.1.2-publication/`.
- Follow-up friction: existing #84 (observation latency/timeout) and new #104
  (streamline post-publication verification and reduce observation drift).
- Completed: v0.1.2 annotated tag, GitHub Release, asset upload and
  post-publication verification.
- NOT RUN (out of scope): RubyGems.org publication.
- NOT RUN and non-blocking: optional native MCP artifact, other native
  targets, live Taisan launcher/admission E2E rerun, optional `TAISAN_BIN`
  integration tests, advisory upstream compatibility results as a release
  gate.
