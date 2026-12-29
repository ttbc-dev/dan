# Result: pre-publication repository audit (issue #61)

Status: **audit complete — FAIL on publication readiness**.

> **Addendum (2026-12-29, issue #69):** see
> [pre-publication audit addendum](2026-12-29-pre-publication-audit-addendum.md)
> for remediation status, re-scan results and the updated publication-readiness
> verdict. B-01 and B-02 are cleared; M-01–M-06 are resolved/accepted with
> operational handoff to #70; the audit gate is **PASS / CLEARED**, subject to
> issue #70 Phase A/B and a separate maintainer GO for actual publication.
 No real
credentials, live tokens or private keys were found, and no high-impact action
(history rewrite, evidence deletion, credential revocation, repository
visibility change, release/tag creation, webhook/security setting change) was
performed. Publication has **2 BLOCKER findings** that must be resolved before
the repository is made public:

- **B-01** — non-public content from a separate private repository is present
  in the current tree and in Git history (fixture, docs, pins, tests, probe).
- **B-02** — the vendored Taisan selector schema is Apache-2.0, but the
  repository ships only an MIT `LICENSE` with no Apache-2.0 license copy or
  third-party attribution; the schema is also packaged in the gem.

This report is intentionally **redacted**: no token, private issue text,
private repository URL, personal email address, absolute local path or internal
host alias is reproduced here. Evidence is identified by tracked path/line and
by redacted category. Issue: #61 — Conduct pre-publication repository audit.
Base: `origin/main` `1ed5723` (`issue-61-agent`). Instructions read:
`docs/release-v0.1.md`, `docs/results/2026-12-26-v0.1-release-evidence.md`,
Issue #23 and Issue #61. Repository note: no tracked `AGENTS.md` exists at
base `1ed5723`; the available global agent instructions and repository
contracts/results were used instead.

## Method / Reproduction

- Date: 2026-12-28 (UTC), macOS arm64 audit host, read-only inspection of the
  worktree plus read-only GitHub API/repository queries. No repository settings
  were changed.
- Source/history inventory: `git status`, `git ls-files`, `git log --all`,
  `git ls-remote --heads/--tags origin`, `git log --all --diff-filter=D`,
  deleted-blob inspection, per-commit blob scan for secret-like and
  environment/internal patterns.
- Secret scan: `gitleaks 8.30.1` against the working tree and full history
  (`gitleaks detect --source . --log-opts="--all"`), 242 commits / ~4.71 MB,
  plus a tracked-file scan for GitHub/AWS/private-key/Bearer token shapes.
  Results were reviewed manually; values are redacted here.
- Non-public/local/infrastructure scan: tracked-file and history scans for
  local user paths, internal host aliases, Linux root paths, private sibling
  repository references, local-only upstream commits, worktree paths, personal
  author emails, emails/IPs, `ssh`/`rsync` and `gh auth token` usage.
- External dependencies/licenses: read-only checks of public upstream
  repositories and pinned revisions (`ttbc-dev/taisan`,
  `matz/spinel`, `actions/checkout`, `ruby/setup-ruby`), SHA-256 comparison of
  the vendored schema against the pinned upstream file, gem build to a
  temporary path and archive inspection.
- GitHub/repository settings: read-only `gh api` on repository metadata,
  Actions permissions, workflow default permissions, hooks summary (events /
  active only; webhook URL/secret not inspected), secrets list (names only;
  empty), deploy keys, environments and branch protection/rulesets
  availability. No mutation was made.
- Tests/CI execution: focused audit-relevant tests on CRuby 4.0.10 passed
  (`test/test_toolchain_manifest.rb`: 8 runs / 86 assertions; `test/test_native_artifact_evidence.rb`:
  21 runs / 668 assertions; 0 failures/errors/skips). The full application
  matrix and public-runner workflow execution were **NOT RUN** in this audit;
  existing #21 evidence remains in `docs/results/`. Release tag/publication, repository visibility change and
  native artifact publication were **NOT RUN** by design.

## Surface verdicts (PASS / FAIL / NOT RUN)

| Surface | Verdict | Observed result |
| --- | --- | --- |
| Current source tree | **FAIL** | 845 tracked files at the audit base (plus this audit report), working tree clean, no untracked/build/credential files (`.env`, `*.pem`, `*.key`, `*.gem`, `Gemfile.lock`, etc. absent; only 3 hidden tracked files: `.github/workflows/ci.yml`, `.gitignore`, `.ruby-version`). However the tree contains B-01 private-repository content, B-02 license gap and M-01 local/internal identifiers; packaging findings are M-04/H-01. |
| Git history | **FAIL** | No real credentials found across all reachable history; 15 scanner hits were reviewed as false positives/placeholders (R-01). History retains a removed internal review artifact and superseded evidence with local paths (M-02), personal author email metadata (M-02) and all current B-01 private-repository references. History rewrite was not performed. |
| Credentials / API keys / tokens / secrets | **PASS** | No real token, API key, private key or credential value in tracked files or Git history; no Actions secrets, no deploy keys. Token-handling code reads `gh auth token` / stdin and redacts failure detail; recorded smoke output reports `token_leaked:false`. Gitleaks full-history 15 hits and current-tree 9 hits were reviewed as false positives/placeholders: Taisan selector/fixture `"key": <sha256>` false positives (including 5 current selector outputs and 2 current fixtures), 1 dummy GitHub-token-like test marker, and the 401-probe placeholder (current `invalid-token-probe`; historical 23-character placeholder replaced in current tree). No credential revocation is required. |
| Execution logs, fixtures, snapshots, evidence (non-public information) | **FAIL** | B-01 (private sibling-repository issue payload/metadata in `test/fixtures/github/` and docs/pins) and M-01 (local paths in logs/evidence). Sanitized fixtures also embed verbatim pre-publication issue/PR bodies from this repository itself (M-06) — confirm that exposing them with the repo is intended. |
| Local environment / internal infrastructure information | **FAIL** | M-01: absolute local user paths in 43 files (36 `.log`, 4 `.txt`, 2 `.json`, 1 `.md`), 33 of them containing local worktree paths; an internal Linux host alias in 6 files; Linux root home paths in 4 files; local-only upstream commit references in 11 files (H-02); local `$HOME` toolchain/checkout paths in pins/evidence. No internal/RFC1918 IP addresses or SSH keys found. Decision on redaction/history rewrite is maintainer-owned (M-01/M-02). |
| External code, dependencies, licenses | **FAIL** | B-02: vendored Taisan schema is Apache-2.0 with no license copy/notice in this MIT-only repo and is shipped in the gem. Spinel is public MIT and pinned; GitHub Actions are pinned to immutable commits; no runtime gem dependencies; dev dependencies only `minitest`/`rake` (open-ended, H-01). Native artifact third-party notice for Spinel runtime is unverified (M-05, NOT RUN for distributed binaries). |
| Mandatory dependencies on private repositories | **PASS** | No mandatory private-repository dependency in Core, CLI, selector, tests, CI or release packaging. Optional MCP integration is skipped when its load-path env var is unset; optional Taisan integration is skipped when `TAISAN_BIN` is unset; Taisan protocol schema is vendored and verified byte-identical to public upstream `ttbc-dev/taisan` at `482ce118`; Spinel is public. The optional MCP surface does reference a private sibling repository (B-01) and its pin is not recorded in the `.ruby-version`/Gemfile runtime dependency path. |
| CI configuration and permissions | **PASS** | `.github/workflows/ci.yml`: top-level `permissions: contents: read`; no write permissions, no `pull_request_target`, no repository secrets/env secrets; `actions/checkout` and `ruby/setup-ruby` pinned to full commit SHAs (checkout SHA matches `refs/tags/v4`; setup-ruby SHA resolves in the public repo); repository default workflow permission is `read`, `allowed_actions=all` and `sha_pinning_required=false` (hardening proposals in M-03, no change made). |
| GitHub Actions Private (Blacksmith) / Public (GitHub-hosted) runner switch | **PASS (static) / NOT RUN (public execution)** | Both jobs use `runs-on: ${{ github.event.repository.private && 'blacksmith-4vcpu-ubuntu-2404' || 'ubuntu-latest' }}`, matching TTBC policy: private → Blacksmith, public → standard GitHub-hosted Actions. Evaluates correctly for `push` and `pull_request` repository payloads. Existing implementation respected; no workflow change made. Actual execution on a public GitHub-hosted runner was NOT RUN. |
| Unwanted files included in packaging | **FAIL** | M-04: `gem build` produces 99 files (`.gem` 296 KB); `test/`, `experiments/`, `.github/`, raw logs/evidence files and `Gemfile.lock` are excluded (good). But `docs/**/*.md` and `docs/pins/*.json` include 8 results/evidence markdown files (one with a local absolute path) and 7 pin JSON files (internal host/paths/private-repo/local-only commit refs), plus the Apache-2.0 schema without attribution. Adding this audit report will add it to future gems via the same glob. |
| Release tag / artifact publication / visibility change | **NOT RUN (by design)** | Repository remains private; no tag, release, visibility change, webhook or security setting change was made. Native artifacts are not committed to the tree; no binary redistribution was performed. |

## Findings

### BLOCKER

#### B-01 — Non-public content from a separate private repository is present in tree and history

- **Classification:** BLOCKER (cross-repository non-public information;
  current tree **and** Git history).
- **Evidence (redacted):**
  - `test/fixtures/github/rest-issue-not-planned.json` contains the verbatim
    title, body, repository URL and ADR link of a closed issue from the
    private upstream MCP repository (the issue title/body and URL are not
    reproduced here). `docs/github-observation-v1.md:281` labels this fixture
    as that private repository's issue #15; `experiments/github-api/probe.sh:52`
    records the private endpoint; `docs/results/2026-12-21-github-api-verification.md`
    repeats the private repository/issue reference and its Notes claim that
    all fixture issue text is public project text (incorrect while that
    repository remains private).
  - `docs/pins/ruby-mcp.json:5-49` records the private repository URL, pinned
    private commit hash, API surface and non-public gate/milestone/issue state
    (issue/milestone numbers, closed timestamps). `docs/mcp-v1.md:17-24`,
    `docs/results/2026-12-23-mcp-consumer.md:21-25,49-50`,
    `docs/technical-spec-v0.1.md:6,63,246-249`, and
    `test/test_mcp_adapter.rb:579` repeat private repository references,
    commit hashes or links. `test/fixtures/github/rest-pr-merged-1.json:5`
    mentions the name in this repository's own PR title (lower risk).
  - `docs/pins/ruby-mcp.json` is packaged into the gem (`docs/pins/*.json`),
    and `docs/mcp-v1.md`/technical spec are packaged via `docs/**/*.md`.
  - All of the above are committed history, not just the current tree.
- **Why blocking:** making `dan` public publishes another private
  repository's issue content, commit identifier and internal metadata, and
  leaves public links/pins that cannot resolve without access to that private
  repository. This is a leak that a follow-up commit cannot remove from
  history.
- **Remediation options (not performed):**
  1. Make the optional MCP upstream repository public before publishing `dan`
     (maintainer decision; also re-review that repository's own publication
     readiness).
  2. Keep the upstream repository private: replace
     `test/fixtures/github/rest-issue-not-planned.json` with synthetic/public
     fixture data, remove or redact private-repo URLs, commit hashes, issue
     metadata and links from docs/pins/tests/probe, and mark optional MCP as
     unavailable/deferred for public v0.1; then rewrite all affected Git
     history (force-push) or publish a fresh history. A normal follow-up
     commit is insufficient while the old history is public.
  3. Audit/coordinate any consumers of the pinned release evidence before any
     history rewrite; rewriting history changes commit SHAs referenced by
     `docs/pins/release-v0.1.0.json`, `docs/pins/native-artifacts.json` and
     source manifests.

#### B-02 — Vendored Apache-2.0 Taisan selector schema ships in an MIT-only repository/gem without license attribution

- **Classification:** BLOCKER (license compliance before public
  redistribution).
- **Evidence (redacted):**
  - `schemas/taisan.selector-protocol.v1.schema.json` is byte-identical to
    `ttbc-dev/taisan` commit `482ce118...` file
    `docs/selector-protocol.schema.json` (verified SHA-256
    `aaffbbb820f338ee0faff9bfebeeba10ee4057fd14da595febec33996919415f`
    matches the public upstream raw file).
  - Upstream `ttbc-dev/taisan` is **Apache-2.0** (`LICENSE-APACHE`); this
    repository's root `LICENSE` is MIT (`Copyright (c) 2026 TTBC`) and there
    is no `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY_NOTICES` or attribution
    notice for the copied schema. `docs/pins/taisan-selector-protocol.json`
    records the copy/commit but not a license.
  - `dan.gemspec` ships `schemas/**/*.json`; the built gem contains
    `schemas/taisan.selector-protocol.v1.schema.json`.
- **Why blocking:** Apache-2.0 redistribution requires providing a copy of
  the Apache-2.0 license and retaining applicable notices; the current
  repository/gem states MIT only. Public source publication and gem
  distribution would omit required attribution.
- **Remediation options (not performed):**
  1. Add the Apache-2.0 license text and a third-party notice/attribution file
     covering the vendored Taisan schema (and reference it from `README.md` /
     `LICENSE` / `dan.gemspec`); include the notice in the gem.
  2. Alternatively, replace vendoring with a generated/independently authored
     schema under a compatible license (requires contract re-verification and
     updating the pin/tests).
  3. Confirm whether upstream has a `NOTICE` file that must be retained
     alongside the Apache-2.0 license.

### MAINTAINER DECISION

#### M-01 — Local environment / internal infrastructure identifiers in current tree and evidence

- **Classification:** MAINTAINER DECISION (redact + history rewrite vs
  accept as low-sensitivity evidence).
- **Evidence (redacted):**
  - Absolute macOS user/home paths appear in 43 tracked files under
    `docs/results/` (36 `.log`, 4 `.txt`, 2 `.json`, 1 `.md`), including
    compile/syntax/test logs, `docs/results/2026-12-23-mcp-consumer/sdk-smoke-*.json`,
    `docs/results/2026-12-24-taisan-selector-integration/toolchain.txt`,
    `docs/results/2026-12-26-native-artifacts/**/runtime-sha256.txt`, and
    `docs/results/2026-12-26-v0.1-release-evidence/issue-21-independent-review.md:3`.
    33 of these logs contain a local automation worktree path.
  - An internal Linux host alias appears in 6 files:
    `docs/pins/probe-environment.json:14,36`,
    `docs/pins/native-artifacts.json:221`,
    `docs/results/2026-12-19-native-api-probe.md:16`,
    `docs/results/2026-12-26-native-artifacts.md:36,92-98`,
    `docs/results/2026-12-26-v0.1-release-evidence.md:48,104` and the
    independent review markdown (`:3,10`).
  - Linux root home paths appear in 4 files (`docs/pins/native-artifacts.json`,
    `docs/results/2026-12-19-native-api-probe/spinel-linux-x86_64/toolchain-{build.log,sha256.txt}`,
    `docs/results/2026-12-26-native-artifacts.md`).
  - Commands in `docs/pins/native-artifacts.json` and results docs show
    `gh auth token | ssh <internal-host>` (the token is not stored in the
    repository; it is piped, and the smoke driver/redaction tests guard
    leakage).
  - `docs/results/2026-12-26-v0.1-release-evidence/issue-21-independent-review.md`
    and `docs/results/2026-12-26-v0.1-release-evidence.md` are packaged into
    the gem and contain local paths/internal host references.
- **Remediation options (not performed):** redact current-tree occurrences to
  placeholders and, if full history must be public, rewrite history (see M-02
  impact); or accept as low-sensitivity development-evidence disclosure. If
  accepted, consider not shipping evidence markdown/pins in the gem (M-04).
  Prefer not to expose internal SSH alias/commands in public docs unless needed
  for reproducibility.

#### M-02 — Removed internal review artifact and superseded evidence remain in Git history; personal email in commit metadata

- **Classification:** MAINTAINER DECISION (history rewrite is high-impact and
  not performed).
- **Evidence (redacted):**
  - `.review-target.md` was added early and deleted in commit `45ae1ab`
    ("Drop leaked review artifact ..."). The blob remains reachable in
    history and contains internal reviewer instructions/invariants metadata,
    a base SHA, and absolute local worktree/automated-review paths
    (values redacted). 468 paths exist only in history, including the
    superseded `docs/results/2026-12-24-native-artifacts/**` evidence set,
    which also contains local absolute paths.
  - Commit author metadata for the history uses a personal email address on
    283 commits (plus 3 local agent email identities and GitHub noreply
    committers). The personal address would be exposed by a public Git
    history.
  - Remote heads: `main` + 8 `issue-*-agent` branches, no tags. Seven remote
    heads are ancestors of `main`; `issue-2-agent` has 12 unique commits and
    contains no additional secret/local-path findings beyond the same
    private-repository docs references. All remote branches will become
    public on visibility change.
  - No real credential/token was found in the deleted artifact or history
    (R-01).
- **Why history rewrite is high-impact (not done):** many release pins,
  artifact manifests and evidence documents bind exact commit SHAs
  (`docs/pins/release-v0.1.0.json`, `docs/pins/native-artifacts.json`,
  `docs/results/.../source-commit.txt`, source manifests). Rewriting history
  invalidates those SHAs/provenance and requires coordinated evidence
  re-anchoring and force-push; a clean squashed/fresh repository also loses
  original provenance. Publishing as-is exposes local paths/review metadata
  and personal email.
- **Remediation options:** (a) accept history as-is (document privacy impact);
  (b) rewrite history with `git filter-repo` to drop `.review-target.md`/old
  evidence and replace author emails, then re-anchor release pins/evidence and
  coordinate force-push/release; (c) publish a fresh cleaned repository/history
  and explicitly mark older commit references as unavailable; (d) at minimum
  prune stale remote issue branches (and confirm whether `issue-2-agent`
  should be deleted) before visibility change.

#### M-03 — Repository settings, webhook and security hardening before public switch (confirmation only)

- **Classification:** MAINTAINER DECISION (no settings/webhook changes made).
- **Current read-only observations:**
  - Repository is private; `has_issues:true`, `has_wiki:false`,
    `has_discussions:false`, `allow_forking:false`,
    `delete_branch_on_merge:false`, no tags, no environments, 0 Actions
    secrets, 0 deploy keys.
  - **1 active webhook** subscribed to `pull_request` (destination and secret
    not inspected). After public visibility it will receive `pull_request`
    events including fork PR activity; confirm whether the target, secret and
    delivery policy are still appropriate, or disable/replace before making
    the repository public. Do not change without maintainer approval.
  - Actions: `enabled:true`, `allowed_actions:all`,
    `sha_pinning_required:false`; workflow default permission is already
    `read` (PASS). Both workflow actions are pinned in YAML, but repository
    enforcement of pinning is not enabled. Consider restricting allowed
    actions / enabling SHA pinning enforcement.
  - Branch protection/rulesets API returns 403 on the private free plan
    ("Upgrade to GitHub Pro or make this repository public"); after public
    switch, configure protection for `main` (PR review/status checks) if
    desired.
  - `security_and_analysis:null` (no secret scanning/push protection observed
    on private repo); after public switch enable secret scanning, push
    protection, Dependabot alerts/updates and review Actions permissions.
    (`vulnerability-alerts` API returned 404 on private repo; not enabled.)
  - 8 remote issue branches are still published; decide cleanup before
    visibility change (see M-02).
- **Remediation proposals:** review/disable webhook or confirm internal
  endpoint hardening; enable branch protection, secret scanning/push
  protection, Dependabot and restricted Actions pinning after/at public
  switch; decide `allow_forking`/`delete_branch_on_merge`/branch cleanup.
  These are proposals only; no webhook or security setting was changed.

#### M-04 — Packaging includes internal evidence, pins and future audit reports

- **Classification:** MAINTAINER DECISION (gem content policy).
- **Evidence (redacted):** `gem build dan.gemspec` → 99 files, 296 KB. Excluded
  from the gem: `test/`, `experiments/`, `.github/`, raw logs/evidence files
  (`.log`, `.stdout`, `.stderr`, `.rc`, `.elapsed`, `.sha256`) and
  `Gemfile.lock` (not tracked). Included: 52 `lib/` files, 3 `exe/` files,
  6 schemas, 35 other docs, 8 `docs/results/*.md` (including
  `docs/results/2026-12-26-v0.1-release-evidence/issue-21-independent-review.md`
  with a local path), 7 `docs/pins/*.json` (containing internal host/paths,
  private-repo references and local-only commit references), 1
  `docs/examples/README.md`, `README.md`, `LICENSE`, `toolchain.json`.
  `docs/**/*.md` will also include this audit report in future builds.
  Example data files under `docs/examples/` (YAML/JSON/Ruby) are not in the
  gem, while `docs/release-v0.1.md` describes them as source/evidence bundle
  files; confirm this is intentional.
- **Remediation options:** narrow `spec.files` to public runtime docs/contracts
  and exclude `docs/results/**`, internal pins/audit reports (or replace with
  redacted/public versions), and add third-party notices (B-02); alternatively
  explicitly accept evidence shipping after redacting it and confirming it is
  not unwanted. Re-build and inspect gem after any cleanup.

#### M-05 — Spinel MIT notice for native artifacts is not documented (verification NOT RUN)

- **Classification:** MAINTAINER DECISION / NOT RUN for distributed binary
  composition.
- **Observation:** Spinel is public and MIT (`matz/spinel`, tag
  `2026.11.29` / commit `355f03cb...`, `LICENSE` MIT). This repository commits
  pins and hashes but no native binaries; `docs/release-v0.1.md` describes
  future native bundles for macOS arm64 and Linux x86-64 built with Spinel.
  The repository has no third-party notice for Spinel. Whether the compiled
  artifacts embed Spinel runtime code (statically linked) was not determined
  in this audit (no build/artifact inspection performed).
- **Remediation options:** before publishing native artifacts, inspect binary
  composition and, if Spinel runtime portions are redistributed, include the
  Spinel MIT copyright/permission notice in the repository/release bundle
  (and any OpenSSL notices if applicable; OpenSSL is dynamically linked system
  dependency per `docs/native-artifacts-v1.md`, not vendored). Do not publish
  artifacts before this check.

#### M-06 — Sanitized fixtures contain verbatim pre-publication issue/PR text from this repository

- **Classification:** MAINTAINER DECISION (confirm exposure with visibility
  change).
- **Evidence (redacted):** `test/fixtures/github/rest-issue-{12,14,15,16,23}.json`,
  `rest-pr-payload.json`, `rest-pr-merged-1.json`, `native-dependencies.json`,
  `source-native-secondary-read.json`, `source-pagination-*.json`,
  `source-transcript-happy.json` include verbatim titles/bodies/metadata
  captured from this repository's pre-publication issues/PRs (and public
  `cli/cli`/`taisan` data). `sanitize.py` and
  `test/test_github_mapping.rb` strip identities/private owners and enforce
  sanitization; no tokens or local paths were found in these fixtures. Making
  the repo public will also expose the repository's issues/PRs themselves;
  confirm that including these copies (e.g., roadmap/PR text, references to
  the optional MCP repository) is intended and that no issue/PR body contains
  information that should not be public.
- **Remediation options:** confirm publication of issue/PR history and
  fixtures, or replace/redact fixture bodies (and B-01 private-repo fixture)
  before visibility change; update tests accordingly. No changes made.

### HYGIENE

#### H-01 — Development dependencies are open-ended; no lockfile tracked; gem build warnings

- **Classification:** HYGIENE.
- **Evidence:** `Gemfile`/`dan.gemspec` declare `minitest >= 5.0` and
  `rake >= 13.0` without upper bounds; `Gemfile.lock` is gitignored/untracked;
  `gem build` emits "open-ended dependency ... not recommended" warnings.
  CI resolves latest matching gems at run time. No runtime gem dependencies
  are declared (`require "dan"` stays stdlib-only).
- **Recommendation:** constrain dev dependencies with compatible ranges or
  commit a lockfile/CI resolution policy if reproducibility matters.

#### H-02 — Local-only Taisan commit evidence remains referenced (already marked upstream-unverifiable/NOT RUN)

- **Classification:** HYGIENE (disclosed limitation; no credential/secret).
- **Evidence:** a local-only Taisan commit hash absent from public
  `ttbc-dev/taisan` is referenced in 11 files (`docs/taisan-selector-v1.md`,
  `docs/taisan-wire-mapping-v1.md`, `docs/release-v0.1.md`,
  `docs/pins/{release-v0.1.0,taisan-selector-protocol}.json`,
  `docs/results/2026-12-24-taisan-selector-integration.md`,
  `docs/results/2026-12-24-taisan-selector-integration/toolchain.txt`,
  `docs/results/2026-12-26-v0.1-release-evidence.md`,
  `docs/results/2026-12-26-v0.1-release-evidence/issue-21-independent-review.md`,
  `test/test_taisan_integration.rb`, `test/test_taisan_wire.rb`). Release docs
  already mark live E2E against public `482ce118` as NOT RUN and the recorded
  evidence upstream-unverifiable; `docs/pins/taisan-selector-protocol.json`
  pins the schema to public `482ce118` and the vendored copy matches.
- **Recommendation:** retain explicit NOT RUN labeling; if desired, re-run the
  live launcher/admission integration against public Taisan `482ce118` and
  refresh evidence; do not represent the local-only run as upstream-verified.

### RESOLVED / verified checks

#### R-01 — Credential/secret scan: no real credentials; all scanner hits are false positives/placeholders

- **Classification:** RESOLVED (no revocation needed; optional scanner-noise
  hygiene).
- **Detail:**
  - Taisan selector/fixture `"key": "<64-hex proposal key>"` hits (10
    historical `docs/results/2026-12-24-native-artifacts/**/selector.stdout`
    hits, 5 current `docs/results/2026-12-26-native-artifacts/**/selector.stdout`
    hits, and current `test/fixtures/taisan/success-response*.json` line 10)
    are public candidate keys/digests, not API credentials.
  - 1 hit is a deliberate dummy GitHub-token-like test marker in
    `test/test_native_artifact_evidence.rb:31` (redaction test).
  - The 401-probe `Authorization: token ...` hits are non-credentials: the
    current tree uses `invalid-token-probe` (`experiments/github-api/probe.sh:65`)
    and comments that it is not a real token; the historical 23-character
    placeholder at `experiments/github-api/probe.sh:54` was replaced in commit
    `b9e387b`. No valid real token exists; no revocation required. If desired,
    add a gitleaks allowlist/config to avoid future scanner noise, or rewrite
    history (M-02) if the placeholder must be removed.
  - Current tree also contains intentional dummy markers in tests
    (additional GitHub-token-like test markers, known AWS documentation example
    key, a test Bearer string in `p03_https_tls.rb`); no real secret values.
  - No Actions secrets (`gh secret list` empty), no deploy keys, no
    `.env`/credential files tracked; `gh` tokens are read via CLI/stdin and
    failure output is redacted (`NativeArtifactSmoke.sanitize_failure_detail`,
    `token_leaked:false` in recorded smoke JSON).
  - Full report files were inspected with values redacted; no `PRIVATE KEY`
    block, live token, AWS key or Bearer credential was found in current tree
    or reachable history.

#### R-02 — Mandatory private-repository dependency: none

- **Classification:** RESOLVED / PASS.
- **Detail:** `require "dan"` contains no network/credential/MCP dependency
  (tests enforce); CI workflow uses only public GitHub/Ruby actions and no
  secrets; optional MCP stdio tests skip when `RUBY_MCP_LIB` is unset; optional
  Taisan integration tests skip when `TAISAN_BIN` is unset; Taisan schema is
  vendored from public `ttbc-dev/taisan` commit `482ce118` (SHA verified);
  Spinel is public MIT. Only the optional MCP docs/pins/fixture reference a
  private sibling repository — tracked as B-01, not a mandatory dependency.

#### R-03 — LLM/network/read-only boundary and packaging file exclusions verified

- **Classification:** RESOLVED / PASS (for inspected surfaces).
- **Detail:** no LLM/credential files or hidden artifacts in tracked tree;
  `test/`, `experiments/`, `.github/`, raw logs/lockfile excluded from gem
  (M-04 covers included docs/pins); no submodules, no tags, no committed
  `.gem`/binary artifacts; `.gitignore` covers bundle/vendor/gem/lock/graft
  artifacts; source tree working tree clean. CI permissions read-only and
  runner selector matches TTBC policy.

## NOT RUN / unperformed intentionally

- **Repository visibility change:** NOT RUN — repository remains private.
- **Release tag creation / artifact publication:** NOT RUN — per Issue #61
  and release constraints; no native binaries distributed.
- **History rewrite / evidence deletion / credential revocation:** NOT RUN —
  high-impact actions intentionally not performed; see B-01, M-01, M-02 and
  R-01 for reasons/options.
- **Webhook/security settings changes:** NOT RUN — read-only inspection only;
  proposals in M-03.
- **Full test matrix / syntax suite in this audit:** NOT RUN — audit focused
  on repository/history/config/packaging; existing release evidence remains in
  `docs/results/2026-12-26-*`.
- **Actual workflow execution on public GitHub-hosted runner:** NOT RUN —
  static selector review only (PASS).
- **Native artifact binary composition / Spinel runtime license check:**
  NOT RUN — no artifact build/inspection performed (M-05).
- **Live Taisan launcher/admission re-run against public `482ce118`:**
  NOT RUN — existing recorded evidence remains upstream-unverifiable
  (H-02); optional CI leg skips without `TAISAN_BIN`.
- **Webhook destination/secret inspection:** NOT RUN — only events/active
  status were read; no URL/secret values were fetched or changed.
