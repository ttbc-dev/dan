# Result: pre-publication audit addendum (issue #69)

Status: **publication readiness NOT CLEARED — FAIL**. This addendum updates
the issue #61 audit ([2026-12-28 audit](2026-12-28-pre-publication-repository-audit.md))
and the release checklist after the issue #69 remediation work. It is
intentionally **redacted**: no token, secret, private repository name/URL/
commit, personal email address, absolute local path or internal host alias
is reproduced here. Sensitive working material was kept outside the
repository in a private local directory and is not tracked.

Date: 2026-12-29 (UTC). Base: `origin/main` `d160bed` (PR #65 merge).
No repository publication, tag/release, history rewrite, secret rotation,
webhook change or repository security-setting change was performed.
Repository remains private.

## Summary of resolution state

| ID | Classification | Status | Publication impact |
| --- | --- | --- | --- |
| B-01 | BLOCKER | **FAIL — NOT CLEARED** | Optional MCP upstream is still private, so its referenced commit, issue content, fixture data and links are not yet publicly verifiable. Independently found non-public references to two archived private scratch repositories created for #62 in the current tree and reachable history. Do not publish. |
| B-02 | BLOCKER | **PASS — CLEARED** | Dual **MIT OR Apache-2.0** licensing, complete applicable third-party notices/license texts, schema origin/pin and package/native archive legal-file inclusion are implemented and verified. |
| M-01 | MAINTAINER DECISION | **OPEN** | Local paths/internal host identifiers remain in source-tree evidence and in GitHub issue/PR content; gem no longer ships internal evidence/pins. Accept residual exposure or approve redaction/history rewrite. |
| M-02 | MAINTAINER DECISION | **OPEN** | Personal email metadata, removed internal review artifact and superseded local-path evidence remain in Git history; stale remote branches/tags remain. Accept, rewrite history (re-anchoring pins/manifests), or publish fresh history. |
| M-03 | MAINTAINER DECISION | **INVESTIGATION COMPLETE — DECISION OPEN** | Active `pull_request` webhook (Hermes internal receiver, secret present, TLS verification enabled) would receive public fork-PR events; security hardening and branch cleanup are proposed only. No mutation made. |
| M-04 | PACKAGE HYGIENE | **PARTIAL — GEM ALLOWLIST IMPLEMENTED; SOURCE RETENTION DECISION OPEN** | Gem uses a deliberate user-facing allowlist and excludes results/pins/internal release-evidence docs; evidence remains in the source tree pending public-disclosure approval (M-01/M-02/M-06). |
| M-05 | MAINTAINER DECISION / VERIFICATION | **PASS — RESOLVED** | Native binaries confirmed to embed Spinel runtime and mruby-derived code; required Spinel/mruby notices and Spinel bundled-json attribution added to source, gem and native archive layout. OpenSSL remains an external host dynamic dependency, not bundled. Spinel pin unchanged. |
| M-06 | MAINTAINER DECISION | **OPEN** | Sanitized fixtures and repository issue/PR content contain pre-publication text; confirmation of intended publication or fixture redaction/replacement is still maintainer-owned. |
| H-01 | HYGIENE | **OPEN** (unchanged) | Open-ended development dependencies; no lockfile. No publication blocker. |
| H-02 | HYGIENE | **OPEN** (unchanged, disclosed limitation) | Local-only Taisan commit references remain explicitly marked upstream-unverifiable/NOT RUN; public pinned schema remains byte-identical. |
| R-01 | RESOLVED | **PASS** | No real credentials/tokens/private keys in current tree/history; all scanner hits classified as false positives/placeholders. No revocation required. |
| R-02 | RESOLVED | **PASS** | No mandatory private-repository dependency in Core/CLI/selector/CI/package. |
| R-03 | RESOLVED | **PASS (inspected surfaces)** | Core/read-only boundaries and package exclusions verified; new gem allowlist enforces exclusion of internal evidence/pins. |

## B-01 — cross-repository disclosure (FAIL — NOT CLEARED)

### Required verification after upstream publication: NOT RUN / blocked

Read-only check on 2026-12-29 UTC confirmed the optional MCP upstream
repository is still **private** (`visibility: private`). Its pinned commit,
referenced issue content, fixture payload and links are therefore not publicly
available. Because maintainer direction is to publish that repository first
and verify the exact referenced metadata before clearing B-01, B-01 remains
**FAIL / NOT CLEARED**. No publication of that repository or Dan was
performed.

Pending verification once public: check the exact pinned commit exists and is
reachable, the referenced issue/fixture text and links resolve publicly, the
pin/gate metadata is intentionally public, and both the current tree and
reachable history are authorized for disclosure.

### Independent scan for remaining non-public material (PASS for discovery, FAIL for remediation)

Scanned the latest tracked tree, reachable Git history, all repository
issues (33) and pull requests (34), recent CI logs (push and pull_request
runs) and the current repository settings/webhook metadata read-only:

- Known private-repository references related to the optional MCP upstream
  remain in current files and history (fixture, docs, pins, tests, probe,
  results) — the original B-01 scope.
- **New finding (B-01 scope, independent of the optional MCP upstream):** the
  two temporary private scratch repositories created for #62 are still
  **private and archived**, and their repository names, repository/issue
  identifiers and command lines appear in two current-tree files (the #62
  live-verification results document and a test file) and in the #62
  commits reachable from `main`. They contain synthetic verification issues,
  not real project data or secrets, but a public Dan tree/history would
  disclose private repository identifiers and dead links.
  - Narrow remediation (requires maintainer approval before any history
    rewrite/deletion): (a) redact current-tree references to neutral
    placeholders/synthetic public test targets and update the associated
    test expectations; and (b) either accept residual exposure of the
    synthetic scratch-repo names/commands in historical commits, or rewrite
    history and re-anchor pins/manifests. No history rewrite or deletion was
    performed.
- No content from other known private TTBC repositories was found in the
  current tree, reachable history, issues/PRs or scanned CI logs.
- Historical references to non-existent/dead repository names
  (`ttbc-dev/spinel`, local clone-directory names in old evidence logs) are
  local-path/history hygiene findings under M-01/M-02, not current source
  content from a private repository.
- `gitleaks 8.30.1` (redacted reports kept outside the repository) found 21
  current-tree and 22 history hits, all reviewed as false positives: candidate
  proposal keys/sha256-shaped selector fixtures and output, and
  token-like test/probe placeholders. No real credential, private key or
  token was found. No rotation required.

## B-02 — license alignment and third-party notices (PASS — CLEARED)

Implemented and verified:

- Added project dual-license texts **MIT OR Apache-2.0**:
  `LICENSE-MIT` (`Copyright (c) 2026 TTBC`, SHA256
  `dca28a81932125e1cba031e716e84385aa4b8184cb25b646140432def392f8df`) and
  `LICENSE-APACHE` (standard Apache License 2.0 text, SHA256
  `cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30`).
  Removed the conflicting MIT-only root `LICENSE`.
- Updated `dan.gemspec` to `spec.licenses = ["MIT", "Apache-2.0"]` and
  `metadata["license_expression"] = "MIT OR Apache-2.0"`; updated README,
  release notes, usage guide, native contract, packaging/release docs and
  asset terms. Preserved the separately licensed hero artwork terms in
  `assets/LICENSE.md`.
- Vendored Taisan schema verified at exact pin `ttbc-dev/taisan`
  `482ce118eccfb17b48d9b8c754fac2d00c8468f0`: upstream README and Cargo.toml
  declare `MIT OR Apache-2.0`, `LICENSE-MIT` copyright is
  `Copyright (c) 2026 Shimpei Takamatsu`, and no schema-specific exception
  was found. Added `licenses/taisan-MIT.txt` and
  `licenses/taisan-Apache-2.0.txt` (exact upstream texts), documented origin,
  pin, copyright and attribution in `NOTICE`, `THIRD_PARTY.md`,
  `docs/licensing.md`, `docs/taisan-selector-v1.md` and
  `docs/pins/taisan-selector-protocol.json`. Frozen schema bytes unchanged
  (SHA256 `aaffbbb820f338ee0faff9bfebeeba10ee4057fd14da595febec33996919415f`).
- M-05 embedded-binary check: inspected pinned Spinel source tree
  (`355f03cb3c2b2fa2ce345dce8986419a0e8b815d`) and a built macOS artifact.
  `nm` shows Spinel runtime symbols (`_sp_gc_*`, `_sp_bigint_*`,
  `_sp_json_*`, `_re_mrb`, etc.), `libspinel_rt.a` carries regexp/bigint/dtoa
  runtime objects and the bundled `json` package is linked. Added exact
  `licenses/spinel-MIT.txt` (Spinel MIT, Copyright (c) 2024- Yukihiro
  Matsumoto), `licenses/mruby-MIT.txt` (mruby-derived portions, Copyright
  (c) 2010- mruby developers) and ruby/json license/notice texts under
  `licenses/ruby-json-*.txt` for the Spinel bundled `json` package
  (implementation follows ruby/json 2.18.0 behavior/layout; no ruby/json
  source files copied at this pin). `otool -L` confirms OpenSSL 3 is a host
  dynamic dependency, not bundled; notices distinguish it and build-only
  tools. Spinel pin retained unchanged.
- Package layouts updated:
  - Source tree carries `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`,
    `THIRD_PARTY.md`, `licenses/**` and `docs/licensing.md`.
  - Gem uses a deliberate allowlist and includes all legal/notice files plus
    user-facing docs (95 files in the rebuilt inspection gem; metadata
    `licenses = ["MIT", "Apache-2.0"]`).
  - Both native archive layouts (same builder for `macos-arm64` and
    `linux-x86_64`) copy `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`,
    `THIRD_PARTY.md`, `licenses/**`, `docs/licensing.md` in addition to the
    executables/schemas/docs; `experiments/release/smoke_distribution.py`
    checks the exact file set and source equality.

## M-01–M-06 — decisions and package hygiene

### M-01 — local paths and internal host identifiers (OPEN)

Re-scan found local absolute user/home paths in 48 tracked files, Linux root
paths in 18, internal host alias references in 7 files (values redacted) and
temporary scratch paths in #60 distribution evidence. The issue/PR scan also
found one affected PR comment (local path) and one affected PR body (internal
host alias). Internal audit/report/evidence and pins are now excluded from the
gem (M-04), but remain in the source tree. **Maintainer decision required:**
accept as low-sensitivity development-evidence disclosure, or approve
redaction of current tree + history rewrite (coordinate with M-02/pins).

### M-02 — history metadata, removed review artifact, stale branches (OPEN)

Re-scan: 343 commits carry a personal author email (3 local agent identities
plus GitHub noreply committers also present); the removed `.review-target.md`
blob remains reachable in history; superseded evidence paths with local
paths remain reachable; 0 tags; 9 remote heads remain (`main` plus 8 old
`issue-*-agent` branches; 7 are ancestors of `main`; `issue-2-agent` has
unique commits). **Maintainer decision required:** accept residual history
exposure, approve history rewrite/fresh history with pin/manifest
re-anchoring and force-push coordination, and prune stale branches. No
history rewrite or branch deletion performed.

### M-03 — webhook and security settings (INVESTIGATION COMPLETE, OPEN)

Read-only investigation of the active webhook: 1 active hook, events
`pull_request`, content type `json`, `insecure_ssl = "0"` (TLS verification
enabled), a secret is configured (value not inspected/exposed), destination
is an internal Hermes HTTPS receiver (URL/hostname and secret redacted).
Public-fork exposure: after the repository becomes public, `pull_request`
events from fork PR activity can be delivered to that internal endpoint
(subject to GitHub delivery behavior); the receiver must verify HMAC/
signatures, authenticate/authorize, bound rate/size and follow the existing
TTBC/Hermes policy, or the hook should be disabled/replaced before public
visibility. **Maintainer decision required**; no webhook was read beyond
metadata (no secret/endpoint value exposed) and no mutation made.

Current repository settings read-only: private; `has_issues: true`;
wiki/discussions false; `allow_forking: false`; `delete_branch_on_merge:
false`; 0 Actions secrets; 0 deploy keys; Actions enabled, allowed all,
`sha_pinning_required: false`; default workflow permission already `read`
(PASS). Security/analysis and branch-protection APIs are unavailable/404 on
the private plan; proposals for public switch remain: enable branch
protection, secret scanning/push protection, Dependabot, restricted Actions/
SHA-pinning enforcement, and decide fork/merge/cleanup settings. No change
made.

### M-04 — gem content policy (IMPLEMENTED; source retention decision OPEN)

Implemented deliberate allowlist in `dan.gemspec`: ships runtime code
(`lib/**/*.rb`, `exe/*`, `schemas/**/*.json`), legal/notice files,
`README.md`, `toolchain.json` and named user-facing contracts/usage/
licensing docs. Excludes `docs/results/**` (audit/reports/evidence),
`docs/pins/**` (internal/private-repo pins), internal release/packaging
working documents, tracker, examples, tests, experiments and CI. Packaged
README links to source-only material use absolute repository URLs. Regression
tests and smoke checks enforce the allowlist and required legal files.
Retaining reproducibility evidence in the source tree for public disclosure
remains covered by the open M-01/M-02/M-06 decisions.

### M-05 — Spinel and third-party notices (PASS — RESOLVED)

Embedded composition verified and notices shipped as detailed under B-02
above. Spinel pin/functional scope unchanged. Final release artifacts still
require a separate clean rebuild/re-smoke after the source changes; no
artifact was published.

### M-06 — issue/PR-derived fixtures and issue/PR publication (OPEN)

No new secret/token/local-path finding in fixtures; sanitized fixtures still
embed pre-publication issue/PR bodies from this repository itself, and the
repository's issues/PRs become public with the repository. The issue/PR scan
found the M-01 items in PR #26/#49 described above and optional-MCP upstream
references; it did not find private scratch-repo names in issue/PR content.
**Maintainer decision required:** confirm publication of issue/PR history and
issue/PR-derived fixtures as-is, or approve fixture redaction/replacement and
tracker-content cleanup. No fixture or tracker content was changed.

## Verification performed (PASS / FAIL / NOT RUN)

| Check | Result | Detail |
| --- | --- | --- |
| `bundle exec rake check` on CRuby 4.0.10 | **PASS** | syntax + full suite: 723 runs, 11748 assertions, 0 failures, 0 errors, 11 skips (optional MCP/Taisan integration legs skip without env binaries) |
| `bundle exec rake check` on CRuby 3.4.13 | **PASS** | 723 runs, 11748 assertions, 0 failures, 0 errors, 11 skips |
| CRuby 4.0.10 frozen-string oracle `RUBYOPT=--enable-frozen-string-literal` | **PASS** | 723 runs, 11748 assertions, 0 failures, 0 errors, 11 skips |
| License/package regression tests (`test/test_licensing.rb`, bootstrap/package checks) | **PASS** | included in the suite above: dual license texts, gem license metadata, allowlist exclusions, Taisan pin/schema SHA, third-party notice files and native builder/smoke legal-file coverage |
| `gem build dan.gemspec` + metadata/content inspection | **PASS** | built `dan-0.1.0.gem`; `licenses = ["MIT", "Apache-2.0"]`; `metadata.license_expression = "MIT OR Apache-2.0"`; 95 files; includes legal/notice/license files, excludes results/pins/internal docs |
| Gem clean-install smoke (`smoke_distribution.py --mode gem`) | **PARTIAL — package/license/install checks PASS; live GitHub leg FAIL** | source-clean, metadata/licenses, contents, source match (95 files), install, schema discovery, dependencies, CLI/selector/replay and token scan all PASS; the live GitHub observation driver returned `not_an_issue` because current repository issue #70 has a `Dependencies` section referencing merged PR numbers (correct fail-closed adapter behavior; #60 evidence pin is stale after #69/#70 were opened). No secret leak. |
| Native archive build/smoke with new legal layout (macOS arm64) | **PARTIAL — layout/build/provenance/runtime checks PASS; live GitHub leg FAIL** | archive built from the clean issue commit with pinned Spinel; archive contents include legal/notice/license files and `docs/licensing.md`, deterministic layout/modes, provenance/source match, fixed compile path, no developer path leak, approved dynamic libs only, schema tamper rejection and token scan all PASS; live GitHub leg failed with the same `not_an_issue` caused by current issue #70 content. |
| Native archive rebuild/smoke (Linux x86_64) | **NOT RUN** | builder and smoke expected layout updated identically for both targets; final Linux rebuild/smoke belongs to the separate clean release build (historical artifacts predate legal files). |
| Current CI on latest `main` (run 52421036046), earlier PR run (52420630706) and PR #71 CI (run 52425908982) | **PASS** | latest main CI success; earlier PR CI success; PR #71 all three matrix jobs (CRuby 3.4.13, CRuby 4.0.10, frozen-string-literal oracle) PASS; logs scanned for local paths/internal hosts/private refs/token shapes: 0 hits; no artifacts present |
| B-01 upstream publication verification | **NOT RUN / BLOCKED** | upstream optional MCP repository still private on 2026-12-29 UTC |
| Repository visibility change / tag / release / publication | **NOT RUN (by design)** | repository remains private; no tag/release/artifact publication |
| History rewrite / evidence deletion / branch deletion / secret rotation | **NOT RUN (no approval)** | open under B-01/M-01/M-02; no mutation |
| Webhook/security setting mutation | **NOT RUN (no approval)** | read-only metadata inspection only; M-03 open |
| Public GitHub-hosted runner execution | **NOT RUN** | workflow selector remains private→Blacksmith / public→GitHub-hosted; public execution unverified |
| Live Taisan integration / optional MCP stdio legs in CI | **NOT RUN** (skipped by design) | require `TAISAN_BIN` / `RUBY_MCP_LIB`; existing evidence unchanged |

## Final publication-readiness verdict

**FAIL — NOT CLEARED.** B-02 and M-05 are cleared and package/license
regression checks PASS, but publication remains blocked by:

1. **B-01**: optional MCP upstream is still private; its referenced commit/
   issue/fixture/link metadata cannot yet be verified as public/authorized.
2. **B-01 (independent)**: referenced private archived scratch repositories
   from #62 appear in current tree and reachable history; requires narrow
   current-tree redaction and either approved history rewrite or express
   acceptance of residual synthetic identifier exposure.
3. **Open maintainer decisions**: M-01 (local paths/internal host identifiers
   in source evidence and PR content), M-02 (personal email/history review
   artifact/stale branches), M-03 (webhook receiver/public-fork exposure and
   repository security hardening), and M-06 (publication of issue/PR-derived
   fixtures and tracker content).

Do not make the repository public, create the v0.1.0 tag/release, publish
packages or rewrite history until the pending approvals and B-01 verification
are recorded.
