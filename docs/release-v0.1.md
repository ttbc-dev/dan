# Dan v0.1 — Release packaging, evidence index and checklist

Status: **released and verified — Dan v0.1.0 published on 2026-12-29**
(GitHub Release: https://github.com/ttbc-dev/dan/releases/tag/v0.1.0). Machine-readable release record:
[docs/pins/release-v0.1.0.json](pins/release-v0.1.0.json)
(`dan.release-evidence/v1`); final distribution pin:
[docs/pins/distribution-v0.1.0.json](pins/distribution-v0.1.0.json).
Executed results:
[docs/results/2026-12-29-v0.1.0-release-candidate.md](results/2026-12-29-v0.1.0-release-candidate.md)
and historical [issue #21 evidence](results/2026-12-26-v0.1-release-evidence.md).

Dan v0.1 is a deterministic, read-only, single-issue **Work Selection
Engine** with mandatory CLI and Taisan selector surfaces. MCP is an optional
extra interface and does not block this release. There is no mandatory LLM,
grouping, fairness/allocation, weighted scoring, execution management, custom
rule DSL or other tracker support in v0.1.

## Release identity and toolchain

| Item | Value |
| --- | --- |
| Version | `0.1.0` (`lib/dan/version.rb`, `dan.gemspec`) |
| Base source commit | `a36060fb1d732907432d22972cc9e3ba20840e24` (PR #49 merge, base for issue #21) |
| Product/examples source commit | `6ee8e137be64b2836f9115d2176576c476077dcc` (resolver D-01 fix + issue #21 examples) |
| Final release candidate source commit | `678bf723021e3a2a8a8ba49a4e4fc18f1778d82d` (PR #74 merge; tree `fb7b0f70`; evidence-only commit adds non-shipped results/pins/docs) |
| Examples tree | `docs/examples/` (per-file SHA256 bound in the release pin) |
| Toolchain manifest | `toolchain.json` — SHA256 `99206c9dbdf5bd260a17fd1fa054d2287ba5aec2aec7c92efaf8caf558487e01` |
| Development runtime | CRuby `4.0.10` (`ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM [arm64-darwin25]` on the recorded host) |
| Compatibility matrix | CRuby `3.4.13` and `4.0.10`; exact patch pins in `toolchain.json` and `.github/workflows/ci.yml` |
| Semantic oracle | CRuby `4.0.10` with `RUBYOPT=--enable-frozen-string-literal` |
| Native compiler pin | Spinel tag `2026.11.29`, commit `355f03cb3c2b2fa2ce345dce8986419a0e8b815d` |
| Native targets | `macos-arm64` (macOS 26.7.1 / Darwin 25.6.0 arm64, Apple clang 21.0.0) and `linux-x86_64` (Ubuntu 24.04.5 LTS, Linux 6.8.0-147-generic, glibc 2.39, gcc 13.3.0) |

Tested runtimes and targets are the ones listed above only. The recorded
manual suites ran the CRuby 3.4.13, CRuby 4.0.10 and flagged-oracle legs on
macOS arm64; CI runs `bundle exec rake check` for the same matrix plus the
oracle on Linux x86-64 runners. Windows, Linux arm64, macOS x86-64 and any
other architecture are **NOT RUN**.

### Known limitations (v0.1)

- Single-issue candidates only. No grouping, execution queues, concurrency,
  retries, fairness/allocation/aging, weighted scoring, Plan Publish, PR
  triage, issue creation or LLM fallback.
- Read-only GitHub observation only: no tracker mutation, no proxy/redirect
  following, no connection pooling; failure and rate-limit paths are covered
  by recorded fixtures/fake transport. Non-empty native issue dependency lists
  were verified live on 2026-12-28 using dedicated private scratch
  repositories (issue #62): retrieval, Markdown/native reconciliation,
  BLOCKED/selectability, out-of-scope UNKNOWN and incomplete-coverage
  fail-closed behavior all PASS. Live closed unknown/null closure reason and
  native-list pagination beyond one item remain covered by fixtures (see
  [native dependency live verification](results/2026-12-28-native-dependency-live-verification.md)).
- YAML config uses Dan's bounded pure-Ruby safe parser subset, not Psych;
  multiline quoted scalars, `%YAML`/`%TAG` directives and some flow forms are
  rejected rather than accepted (see `docs/adapter-boundary-notes.md`). JSON is
  an equivalent strict encoding.
- Custom rules are explicit external processes, **not a security sandbox**.
  They inherit ordinary local-user OS permissions; the host clears the child
  environment and forwards only allowlisted non-credential names. The OS may
  still inject platform variables such as `__CF_USER_TEXT_ENCODING` on macOS;
  the contract asserts absence of Dan-held secrets and presence of allowlisted
  values, not exact environment equality. A native release bundle does not
  ship Ruby; a custom rule supplies its own executable or runtime. Replay
  reuses retained external results; re-running the process is a new
  evaluation.
- Non-default `repository_policy.dependencies.completed_state_reasons` are
  rejected fail-closed by `Selection::Service` until the frozen record
  verification fold supports them (`docs/selection-service-v1.md`).
- The retained effective policy is bounded by the record `boundedJson` limit
  (16 KiB / scalar 1024 chars); a config exceeding it is rejected by record
  validation, never truncated.
- Retained replay requires the inline snapshot payload and the effective
  policy in the `dan.selection-record/v1` record. Facts passed only to custom
  rules are invocation inputs and are not retained in the record schema;
  replay reproduces a custom-rule `request_id` only when the same facts are
  supplied by the caller. CLI replay of records requiring invocation facts
  fails closed (`replay_mismatch`).
- Native artifacts are AOT-distributed and dynamically linked, not statically
  linked. Approved outer dependencies are system libSystem / Ubuntu glibc plus
  the OpenSSL 3 pair documented in `docs/native-artifacts-v1.md`; a host
  without the admitted OpenSSL 3 libraries cannot run HTTPS-capable artifacts.
  No artifact links CRuby, libruby, gems or RubyMCP.
- The Taisan protocol pin stays upstream main `482ce118` (schema-matched and
  vendored byte-identically). Issue #59 re-verified the live
  launcher/admission integration against GitHub-verifiable `482ce118` on
  CRuby 4.0.10, CRuby 3.4.13, the frozen oracle and the released native
  `dan-selector` macOS arm64 artifact, and against current main `3d32c17c`
  on CRuby 4.0.10 and the released native `dan-selector` macOS arm64
  artifact (identical protocol docs/schema); see
  [Taisan upstream integration](results/2026-12-28-taisan-upstream-integration.md).
  The earlier local-only `f09179d1` evidence remains upstream-unverifiable
  history. Linux x86-64 native launcher integration is NOT RUN. CI still
  skips the optional integration tests when `TAISAN_BIN` is absent, as NOT
  RUN.
- Optional MCP (`exe/dan-mcp`, ruby-mcp pin `aa67105`) works on recorded CRuby
  legs; its native Spinel artifact is NOT RUN (the pinned ruby-mcp surface is
  refused by Spinel `355f03cb`) and does not block v0.1.

## Versioned release packaging

The release evidence bundle for `0.1.0` consists of:

1. **Source tree** at the release tag: `lib/`, `exe/`, `schemas/`, `docs/`
   (including `docs/examples/`, contracts, pins and results), `test/`,
   `experiments/`, `assets/` (hero illustration and its separate usage
   terms), `toolchain.json`, `Rakefile`, `Gemfile`, `dan.gemspec`,
   `README.md`, `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/`, `docs/licensing.md`, `.github/`.
2. **Ruby gem**: `gem build dan.gemspec` produces `dan-0.1.0.gem`. The
   gemspec uses a deliberate user-facing allowlist: `lib/**/*.rb`, `exe/*`,
   `schemas/**/*.json`, `README.md`, `toolchain.json`, `LICENSE-MIT`,
   `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/**/*`, and the
   user-facing contract/usage/licensing docs listed in `dan.gemspec`; no
   runtime gems are required and the gem metadata declares
   `MIT OR Apache-2.0` (`licenses = ["MIT", "Apache-2.0"]`). Internal audit
   reports and results (`docs/results/**`), internal pin records including
   `docs/pins/**` (which contain private-repository references pending
   B-01), release/packaging working documents, the tracker, tests and
   examples are excluded from the gem but retained in the source tree for
   reproducibility. README links to source-only material use absolute
   repository URLs so the packaged README has no dangling references.
   Example data files are byte-bound in the release pin.
3. **Native target bundles** for `macos-arm64` and `linux-x86_64`: the
   user archives contain `dan`, `dan-selector`, the frozen `schemas/`
   directory beside the executables, `LICENSE-MIT`, `LICENSE-APACHE`,
   `NOTICE`, `THIRD_PARTY.md`, `licenses/**`, `README.md`, `USAGE.md`,
   runtime contracts, example config and `PROVENANCE.json`. The separate
   verification-only harness bundle additionally has `github-smoke` and
   compiled custom-rule fixture binaries (`rules/echo_rule`, `crash_rule`,
   `malformed_rule`, `hang_rule`, `stubborn_rule`) but is never packed into
   user archives. Every artifact SHA256 and approved dynamic library is
   recorded in `docs/pins/native-artifacts.json` and its target/leg manifests.

### Final release candidate artifacts (issue #70)

Rebuilt from a clean checkout of `678bf723021e3a2a8a8ba49a4e4fc18f1778d82d`
with pinned Spinel `2026.11.29` / `355f03cb`; artifacts and `SHA256SUMS` are
stored durably at `$HOME/releases/dan-v0.1.0/` and full smoke/build evidence
is in
[docs/results/2026-12-29-v0.1.0-release-candidate.md](results/2026-12-29-v0.1.0-release-candidate.md)
and `docs/results/2026-12-29-v0.1.0-release-candidate/`.

| Artifact | SHA256 |
| --- | --- |
| `dan-0.1.0.gem` | `560a4fcbd3462e1166c976ae20e8d5aaa9df1b3d36f32287b1fe0831baaeab55` |
| `dan-v0.1.0-macos-arm64.tar.gz` | `4bc447c69f03f4271846a707eb01de6375ad150dea60d81151c45dd790f5bc45` |
| `dan-v0.1.0-linux-x86_64.tar.gz` | `7261f3ab432d08baa04b4c8cd9f5197f1315bb63cd414428d015c7ba50d478f3` |
| `SHA256SUMS` | `0e6e2564e37ec1de38749897d359c495eb07c090da38614b232b45ce0e9e7caa` |

Smoke results: gem clean-install CRuby 3.4.13/4.0.10 **PASS** (48/48 each);
native clean-runtime macOS arm64 **PASS** (44/44); native clean-runtime Linux
x86-64 **PASS** (45/45); live GitHub observation fixed/reverified (digest
`1d399659...`); CI PR #74 and post-merge `main` push **PASS**.

Historical issue #21 native artifact hashes (executed binaries; the full
8-artifact bundle hashes and manifests are in
`docs/pins/native-artifacts.json`; kept for provenance of the earlier
evidence capture):

| Target | Artifact | SHA256 |
| --- | --- | --- |
| `macos-arm64` | `dan` | `668eca6e3e965ea77571377e3f39b39c3c90c0adfa65d81c3c5ef19d0b161c50` |
| `macos-arm64` | `dan-selector` | `90c196c4d4d838f39cd77195dbd5b3da858d387f72d9799c496a831c0d17671d` |
| `linux-x86_64` | `dan` | `d6a9e3a0cc0eb45364a472aaa209945acb800dc06de22d7a95ad5e630c3d42ee` |
| `linux-x86_64` | `dan-selector` | `e3a6431dc227df57732af9a9de86b7ea282b2af8696db1dda228b75f72ea35c8` |

`docs/pins/release-v0.1.0.json` additionally binds the SHA256 of
`docs/pins/native-artifacts.json`, every example file, the toolchain
manifest, the D-01–D-10 evidence index, the Product §12 success-criteria
index, the review results and the NOT RUN list. The committed native
artifact evidence binds the exact compiled source tree at
`6ee8e137be64b2836f9115d2176576c476077dcc` (`source_dirty=0`, rebuilt after
the resolver D-01 fix) with `source-manifest.sha256`
`37206a0a7ce5bc4623f84f8d977a2c9b81906ec83ecf5cf774db6cf55a64c787`
(issues #59 and #62 later changed/added test and smoke-experiment sources
only, and #62 also updated the manifest-tracked harness script
`experiments/native-artifacts/source_provenance.sh`; compiled inputs,
artifact hashes and the Spinel pin are unchanged, so this historical manifest
remains bound to the `6ee8e13` build tree and is not rewritten), per-target compile logs, all five parity legs and both
target/leg artifact manifests. Issue #21's clean-start verification found
that Spinel `355f03cb`
mis-dispatched `profile&.filter` for an open-ended profile with `filter: null`
(native origin `profile` versus CRuby `default`); replacing the two
safe-navigation calls in `lib/dan/policy/resolver.rb` with explicit nil
branches (same semantic behavior) and rebuilding both targets restores byte
parity: all documented CLI commands and retained-replay/explain paths match
CRuby on the macOS arm64 native artifact; the Linux x86-64 native artifact
matches CRuby byte-for-byte for every selection/alternate-format command under
`env -i` and for the custom-rule commands with a user-supplied Ruby 3.2.3 rule
process (see the release results document).

## Release checklist

- [x] Mandatory gate issues #2–#20 complete; each mandatory gate PR is merged
      with independent shadow review present. The observed external GitHub PR
      review state is captured per issue in
      [docs/pins/gate-review-state.json](pins/gate-review-state.json)
      (`coding-worker-shadow-review` reviews/comments; #20 additionally records
      the `/pr-review-v2` rounds and addressed findings in
      `docs/results/2026-12-26-native-artifacts.md`).
- [x] D-01–D-10 have concrete closure evidence in the index below; D-02 is
      optional MCP and explicitly not a release blocker.
- [x] Every Product §12 success criterion has linked executable or example
      evidence in the index below.
- [x] v0.1 examples cover usage/config, differing issue formats and label
      conventions, profile Priority versus Filter, working external custom
      rule, explain and retained replay; all were run clean-start and replay
      bytes/digest matched.
- [x] Release evidence index and artifact hashes were cross-checked against
      the successful matrix legs and target/leg manifests; NOT RUN never
      counts as PASS.
- [x] Core purity, read-only authority, fail-closed semantics and known native
      dependencies reviewed with no unclosed release blocker.
- [x] No mandatory LLM, grouping, fairness, weighted scoring or execution
      management; optional MCP does not block v0.1.
- [x] Tested runtimes, targets and limitations documented in this document
      and `README.md`.
- [x] Project licensing aligned to **MIT OR Apache-2.0** with `LICENSE-MIT`,
      `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/**`, updated
      README/gemspec/package docs and vendored Taisan schema attribution
      (issue #69 B-02). Package and native archive legal-file checks added.
- [x] User-facing gem scope narrowed to a deliberate allowlist excluding
      `docs/results/**`, `docs/pins/**` and internal release/evidence working
      documents from the gem while retaining them in the source tree
      (issue #69 M-04; source-tree evidence retention accepted by the
      maintainer under M-01/M-02/M-06).
- [x] Pre-publication audit gate cleared — see
      [pre-publication audit addendum](results/2026-12-29-pre-publication-audit-addendum.md):
      **PASS / CLEARED** on 2026-12-29. B-01 verified public/authorized
      (`ttbc-dev/ruby-mcp` public with release `v0.1.0`; referenced
      commit/issues/fixture/links checked, current-tree scratch identifiers
      redacted with residual historical synthetic identifiers accepted),
      B-02 and M-05 cleared, M-01/M-02/M-06 accepted, M-03 same TTBC/Hermes
      policy with operational checks handed off to #70, M-04 implemented and
      accepted. Publication remains subject to #70 Phase A/B and a separate
      explicit maintainer GO.
- [x] Final release candidate rebuilt from clean checkout at `678bf72` and
      all four distribution files verified; package/license/provenance/
      runtime-dependency/token checks PASS on gem (CRuby 3.4.13/4.0.10) and
      both native targets; stored in durable maintainer-accessible location.
- [x] Live GitHub observation `not_an_issue` fixed by separating PR/foundation
      references from `## Dependencies` in #70; fail-closed semantics
      unchanged; live observation reverified.
- [x] Gate 1 maintainer approval (candidate / public visibility) — GO
      recorded on issue #70 (comment 8196396903); repository made public.
- [x] Repository metadata/security settings applied and public GitHub-hosted
      CI verified (run 52591268447, all 3 jobs PASS on `ubuntu-latest`).
- [x] Gate 2 publication approval recorded (GO / APPROVED, issue #70 comment
      8196675991); tag `v0.1.0` created at
      `a8d4771cf8009a14f457cb25b460e17d4bebf000` and GitHub Release `v0.1.0`
      published stable at https://github.com/ttbc-dev/dan/releases/tag/v0.1.0.
- [x] Post-publication verification complete: published assets re-downloaded
      with matching SHA256, install/start/smoke PASS on gem (CRuby
      3.4.13/4.0.10) and both native targets, public README/release/license/
      hero links verified, settings/webhook unchanged. See
      [publication and verification results](results/2026-12-29-v0.1.0-publication.md).

## Decision register evidence index (D-01–D-10)

| ID | Decision | Status | Concrete evidence |
| --- | --- | --- | --- |
| D-01 | Spinel + CRuby single Ruby Core, fixed toolchain pin | CLOSED — PASS | `toolchain.json`; `docs/pins/probe-environment.json`; [native API probe](results/2026-12-19-native-api-probe.md); [native artifacts](results/2026-12-26-native-artifacts.md); `docs/pins/native-artifacts.json`; `test/test_toolchain_manifest.rb`, `test/test_native_artifact_evidence.rb`, `test/test_bootstrap.rb` |
| D-02 | MCP outside Core, optional v0.1 | OPTIONAL — not a release blocker | [mcp-v1](mcp-v1.md); [ruby-mcp pin](pins/ruby-mcp.json); [MCP consumer result](results/2026-12-23-mcp-consumer.md); `test/test_mcp_adapter.rb`, `test/test_mcp_stdio.rb` |
| D-03 | External-process custom rules with bounded JSON | CLOSED — PASS | [custom rule host](custom-rule-host-v1.md); [adapter boundary notes](adapter-boundary-notes.md); [native API probe](results/2026-12-19-native-api-probe.md); [native artifacts](results/2026-12-26-native-artifacts.md); [custom-rule example](examples/README.md); `test/test_custom_rule_host.rb`, `test/test_readiness_engine.rb` |
| D-04 | YAML safe-data config, versioned structural predicates | CLOSED — PASS | [adapter boundary notes](adapter-boundary-notes.md); [native artifacts](results/2026-12-26-native-artifacts.md); `schemas/dan.config.v1.schema.json`; [config example](dan.config.example.yaml); `test/test_policy_loader.rb`, `test/test_policy_condition.rb`, `test/test_schema_validator.rb` |
| D-05 | GitHub native + Markdown dependency extractors | CLOSED — PASS (mapping/fixtures + live non-empty native dependency list, issue #62) | [dependency extraction](dependency-extraction-v1.md); [GitHub observation](github-observation-v1.md); [API verification](results/2026-12-21-github-api-verification.md); [source smoke](results/2026-12-22-github-source-smoke.md); [native dependency live verification](results/2026-12-28-native-dependency-live-verification.md); `test/test_dependency_extract.rb`, `test/test_github_mapping.rb`, `test/test_github_source.rb` |
| D-06 | closed/completed only is completed by default | CLOSED — PASS | [dependency resolution](dependency-resolution-v1.md); [GitHub observation](github-observation-v1.md); [API verification](results/2026-12-21-github-api-verification.md); [selection example](examples/selection/backlog.json); `test/test_dependency_resolver.rb`, `test/test_github_mapping.rb` |
| D-07 | Explicit completeness, unknown never promotes | CLOSED — PASS | [selection service](selection-service-v1.md); [dependency extraction](dependency-extraction-v1.md); [availability](availability-v1.md); [GitHub source adapter](github-source-adapter-v1.md); [native artifacts](results/2026-12-26-native-artifacts.md); `test/test_selection_service.rb`, `test/test_availability.rb`, `test/test_snapshot_loader.rb` |
| D-08 | Exact Taisan protocol v1, singleton proposals | CLOSED — PASS: protocol schema/fixtures match upstream pin 482ce118; live launcher/admission E2E PASS against GitHub-verifiable 482ce118 on CRuby 4.0.10, CRuby 3.4.13, frozen oracle and released native macOS dan-selector, and against current main 3d32c17c on CRuby 4.0.10 and released native macOS dan-selector; pin retained because current main docs/schema are byte-identical; historical local-only f09179d1 evidence retained as upstream-unverifiable | [Taisan selector](taisan-selector-v1.md); [wire mapping](taisan-wire-mapping-v1.md); [protocol pin](pins/taisan-selector-protocol.json); [upstream integration result](results/2026-12-28-taisan-upstream-integration.md); [historical integration result](results/2026-12-24-taisan-selector-integration.md); [native artifacts](results/2026-12-26-native-artifacts.md); `test/test_taisan_wire.rb`, `test/test_taisan_selector.rb`, `test/test_taisan_integration.rb` |
| D-09 | Stable semantic digests, full snapshot replay | CLOSED — PASS | [selection service](selection-service-v1.md); [CLI](cli-v1.md); [native artifacts](results/2026-12-26-native-artifacts.md); [release results](results/2026-12-26-v0.1-release-evidence.md); `test/test_canonical_json.rb`, `test/test_selection_record.rb`, `test/test_selection_service.rb`, `test/test_cli_selection.rb` |
| D-10 | Deterministic priority and tie-breaking | CLOSED — PASS | [priority ranking](priority-ranking-v1.md); [selection example](examples/README.md); [native artifacts](results/2026-12-26-native-artifacts.md); `test/test_priority.rb`, `test/test_selection_service.rb`, `test/test_cli_selection.rb` |

## Product §12 success criteria evidence index

Product §12 has 14 success criteria; each maps to executable tests and/or the
clean-start examples (exact test names and paths are also in
`docs/pins/release-v0.1.0.json`).

| ID | Success criterion (Product §12) | Evidence |
| --- | --- | --- |
| S-01 | Switching profiles on the same backlog produces expected different candidates and ordering | [selection example](examples/README.md) + clean-start results; `test_profile_switching_changes_candidates`, `test_profiles_and_whole_field_overrides` |
| S-02 | Milestone priority retains out-of-milestone issues; critical/explicit issues rank first | [selection example](examples/README.md); `test_end_to_end_milestone_profile`, `test_end_to_end_bug_fix_profile`, `test_lower_tier_fallback` |
| S-03 | Filter scope restriction, Priority ranking and lower-tier fallback independently testable | [selection example](examples/README.md) (`--filter` overrides); `test_invocation_filter_overrides_profile_wholesale`, `test_lower_tier_fallback` |
| S-04 | Explicit prioritization does not bypass Readiness, dependencies or standing exclusions | [selection example](examples/README.md); `test_explicit_priority_never_bypasses_gates`, `test_priority_never_bypasses_gates` |
| S-05 | Reference examples demonstrate different issue formats and label conventions without Core changes | [main example](examples/selection/config.yaml), [alternate format](examples/alternate-format/config.yaml), `test_section_rules_table` |
| S-06 | Conditional rules span issue types; built-in and custom rules share one contract incl. working user rule | [custom-rule example](examples/custom-rule/config.yaml); `test_working_user_defined_rule_through_engine`, `test_applicability_unknown_is_not_skip` |
| S-07 | FAIL/UNKNOWN/non-applicability distinguished; mandatory FAIL/UNKNOWN never Ready | [readiness builtins](readiness-builtins-v1.md); `test_aggregate_truth_table_fail_outranks_unknown`, `test_missing_inputs_are_unknown`, `test_applicability_unknown_is_not_skip` |
| S-08 | Unprepared, dependency-blocked or inconclusive issues are not selected | [selection example](examples/README.md); `test_readiness_rule_states_distinguished`, `test_cycles_unknown_and_inflight_distinct`, `test_rejects_unselectable_selected_outcome` |
| S-09 | Different dependency representations yield equivalent graphs and resolution | [dependency extraction](dependency-extraction-v1.md); `test_native_and_markdown_fixtures_yield_equivalent_graphs`, `test_dependency_representations_equivalent` |
| S-10 | Ready issue with incomplete dependency not selected; selectable after completion | [selection example](examples/README.md) (`I_blocked` vs `I_ready_dep`); `test_end_to_end_milestone_profile`, `test_fixture_cases` |
| S-11 | Dependencies outside Filter, cycles, invalid refs, retrieval failures and in-flight distinct | [selection example](examples/selection/backlog.json); `test_cycles_unknown_and_inflight_distinct`, `test_resolve_unobserved_identity_is_unknown`, `test_active_fact_with_unknown_coverage_keeps_both_reasons`, `test_extraction_unresolved_marks_dependency_coverage_incomplete` |
| S-12 | All mandatory use cases work without an LLM | [technical spec](technical-spec-v0.1.md); this document and [examples](examples/README.md); `test_core_loads_without_network_credentials_or_mcp`, `test_core_has_no_runtime_branches_or_metaprogramming`, `test_adapter_boundary_carve_out` |
| S-13 | Records explain reasons/effective config; retained inputs reproduce selection | [selection service](selection-service-v1.md), [CLI](cli-v1.md), [examples](examples/README.md); `test_record_decodes_and_verifies_digest`, `test_record_retains_replay_inputs`, `test_retained_snapshot_replay`, `test_replay_is_offline_and_does_not_rerun_external_rules` |
| S-14 | Contract tests and live integration show Taisan accepts single-issue candidates | PASS: `test_golden_singleton_mapping_matches_wire_fixture`, `test_proposal_key_vectors`; live E2E [Taisan upstream integration result](results/2026-12-28-taisan-upstream-integration.md) — all 7 `test_taisan_integration.rb` scenarios PASS against 482ce118 on CRuby 4.0.10, CRuby 3.4.13, frozen oracle and released native macOS `dan-selector`, and against current main 3d32c17c on CRuby 4.0.10 and released native macOS `dan-selector`; historical `f09179d1` evidence retained as upstream-unverifiable; CI integration leg NOT RUN without `TAISAN_BIN` |

## Core purity, read-only authority, fail-closed behavior and native dependencies

Reviewed implementation and public contracts/examples together; no unclosed
release blocker was found.

- **Core purity — PASS.** `lib/dan` Core is pure over explicit immutable
  values: no network, subprocess, clock, environment, filesystem or LLM calls.
  `test/test_bootstrap.rb` enforces the source bans (no `eval`/dynamic
  dispatch/`method_missing`/`define_method`/reflection, no `Hash#inspect`,
  no engine/version branches, no process/ENV outside the adapter boundary, no
  console/serialization outside the CLI file), verifies `require "dan"` pulls
  no external feature, and checks every adapter primitive stays in contract.
  `test/test_cli_selection.rb#test_cli_and_snapshot_adapter_do_not_read_environment_or_network`
  covers the CLI/snapshot boundary.
- **Read-only authority — PASS.** The GitHub source adapter issues only REST
  GETs and the two fixed read-only GraphQL queries
  (`test/test_github_source.rb#test_only_read_only_requests_are_issued`,
  `#test_token_never_leaks_in_results`). Dan never mutates trackers, reads
  Taisan's execution store or authorizes execution; Taisan owns admission,
  queues and rechecks. CLI, Taisan selector and MCP expose only read-only
  selection/explanation/validation.
- **Fail-closed semantics — PASS.** Mandatory `FAIL`/`UNKNOWN` never becomes
  Ready, `SKIP` is not `PASS`, applicability UNKNOWN is UNKNOWN, malformed or
  timed-out external rules become UNKNOWN, incomplete observation fails the
  whole selection, unknown/missing facts never promote, wrong or malformed
  config/snapshot/record/replay input is classified and fails closed, and a
  valid-empty selection is distinct from errors
  (`test/test_selection_service.rb`, `test/test_cli_selection.rb`,
  `test/test_readiness_engine.rb`, `test/test_custom_rule_host.rb`,
  [native artifact clean-runtime legs](results/2026-12-26-native-artifacts.md)).
  The new examples preserve these semantics: standing exclusions remain under
  an empty Filter override, blocked/not-planned dependencies are not selected,
  custom rule failure is FAIL and non-applicability is SKIP.
- **Known native dependencies — PASS.** Pinned Spinel `2026.11.29` /
  `355f03cb` builds both targets with approved dependencies only (system
  libSystem or Ubuntu libc/libm/ld-linux plus OpenSSL 3 for HTTPS/TLS), as
  checked per artifact in `test/test_native_artifact_evidence.rb`. No
  CRuby/libruby/gem/RubyMCP linkage. Dynamic-library policy, exact artifact
  hashes, compile logs, clean-runtime `env -i` legs and 5-leg byte parity are
  frozen in `docs/pins/native-artifacts.json` and
  `docs/results/2026-12-26-native-artifacts.md`. Optional MCP native artifact
  stays NOT RUN.

## Review state

- Independent static review of the issue #21 changes is preserved verbatim in
  [the issue #21 independent review](results/2026-12-26-v0.1-release-evidence/issue-21-independent-review.md)
  and its findings/resolutions are listed in
  [the release results document](results/2026-12-26-v0.1-release-evidence.md)
  (`## Review state`); it covers this document, the release pin, the examples
  and their contracts, Core purity/read-only/fail-closed review notes and
  artifact-hash cross-checks.
- Mandatory gate issue PR review state observed on GitHub on 2026-12-26 is
  captured in [docs/pins/gate-review-state.json](pins/gate-review-state.json).
- Mandatory gate issues #2–#20 are closed/merged with independent shadow
  review comments on their PRs; the most detailed recorded review state is
  `docs/results/2026-12-26-native-artifacts.md` (`## Review state`, including
  the `/pr-review-v2` rounds and addressed findings for #20) and
  `docs/results/2026-12-23-mcp-consumer.md` (optional #22 shadow review
  follow-ups).
- Unrun checks remain NOT RUN: optional MCP native artifact, other native
  targets, Linux x86-64 native `dan-selector` Taisan launcher integration,
  CI optional Taisan integration leg (no `taisan` binary), release tag and
  publication. Live Taisan launcher integration against reproducible upstream
  `482ce118` / `3d32c17c` is PASS in
  [Taisan upstream integration](results/2026-12-28-taisan-upstream-integration.md).
  Within the live GitHub native-dependency verification (#62), closed
  unknown/null closure reasons, native list pagination beyond one item, live
  multi-repository in-scope native resolution and the secondary native reverse
  read remain NOT RUN (fixture-covered; see
  [native dependency live verification](results/2026-12-28-native-dependency-live-verification.md)).
