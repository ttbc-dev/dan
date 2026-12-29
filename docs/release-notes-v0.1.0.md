# Dan v0.1.0 release notes

Status: **v0.1.0 release notes** (initial public release; prepared
2026-12-26, reconciled for the final release candidate 2026-12-29).
Distribution artifacts are published on the
[v0.1.0 GitHub Release](https://github.com/ttbc-dev/dan/releases/tag/v0.1.0).
Evidence and the release checklist are in
[docs/release-v0.1.md](release-v0.1.md),
[docs/results/2026-12-29-v0.1.0-release-candidate.md](results/2026-12-29-v0.1.0-release-candidate.md),
[docs/results/2026-12-26-v0.1-release-evidence.md](results/2026-12-26-v0.1-release-evidence.md)
and [docs/results/2026-12-26-native-artifacts.md](results/2026-12-26-native-artifacts.md).

## Distribution artifacts

- `dan-0.1.0.gem` — Ruby gem for local installation with CRuby 3.4.x/4.0.x
  (no runtime gem dependencies; no RubyGems.org publication).
- `dan-v0.1.0-macos-arm64.tar.gz` — standalone macOS arm64 native bundle
  (no Ruby runtime required).
- `dan-v0.1.0-linux-x86_64.tar.gz` — standalone Linux x86-64 native bundle
  (no Ruby runtime required).
- `SHA256SUMS` — checksums of the three distribution artifacts above.
- GitHub-generated source archive — created from the approved `v0.1.0` tag.

## Highlights

Dan `0.1.0` is the first release of the deterministic, read-only Work Selection
Engine. It selects actionable single-issue candidates according to explicit
policy and returns explainable, digest-bound selection records. Mandatory
selection paths work without an LLM.

- **Deterministic Core and records.** Eligibility, mandatory Readiness
  aggregation, dependency extraction and resolution, availability, Priority and
  ranking compose into one pure pipeline. A valid selection records per-issue
  evaluations, reasons, coverage, effective configuration and a semantic
  digest, and can be replayed offline from the retained record.
- **Strict configuration and policy.** Frozen `dan.config/v1` schema with
  bounded safe YAML or strict JSON, versioned structural predicates,
  non-overridable `repository_policy` and named `selection_profiles` carrying
  Filter and Priority separately. Readiness and Priority remain separate;
  Priority cannot bypass a gate.
- **Readiness rules.** Built-in rules for required and non-empty sections,
  required labels, resolved checklists and recorded decisions over a bounded
  Markdown subset, plus external-process custom rules over the bounded
  `dan.rule/v1` JSON protocol. Failures and unknown results fail closed.
- **Dependencies and availability.** GitHub-native and configurable Markdown
  dependency extraction feed one deterministic graph resolver. Availability
  checks selectable state, in-flight pull request facts and caller exclusions.
- **Priority and ranking.** Ordered first-match rules, deterministic sort by
  `created_at` or identity, canonical identity tiebreaker and a 1–32 candidate
  limit.
- **Read-only GitHub observation.** REST GETs and fixed read-only GraphQL
  queries map observed facts into a validated `dan.snapshot/v1` snapshot; the
  adapter never mutates a tracker and takes its credential explicitly.
- **Frozen CLI.** `dan select`, `dan explain`, `dan replay`,
  `dan validate-config`, `dan version` and `dan help` with canonical JSON
  output and a documented exit-code taxonomy.
- **Taisan selector executable.** `exe/dan-selector` speaks the pinned Taisan
  Selector Protocol v1 and returns singleton proposals with retained sidecar
  evidence.
- **Optional MCP adapter.** `exe/dan-mcp` exposes `dan.select`, `dan.explain`
  and `dan.validate_config` over the same Core when the pinned `ruby-mcp`
  library is available. MCP is optional and does not block v0.1.

## Native executables

Native artifacts compiled with pinned Spinel `2026.11.29`
(`355f03cb3c2b2fa2ce345dce8986419a0e8b815d`) are verified on:

- `macos-arm64`
- `linux-x86_64`

Native *user* archives contain `dan`, `dan-selector`, the frozen `schemas/`
directory beside the executables, `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`,
`THIRD_PARTY.md`, `licenses/`, `README.md`, `USAGE.md`, runtime contracts,
the example configuration and `PROVENANCE.json`. Verification-only drivers,
compiled custom-rule fixtures, build logs and evidence are not shipped in user
archives. The artifacts are AOT-distributed and dynamically linked to platform
system libraries plus OpenSSL 3; they do not link CRuby, libruby, gems or
RubyMCP. Exact artifact hashes, compile logs, clean-runtime parity and
dynamic-library policies are recorded in
[docs/native-artifacts-v1.md](native-artifacts-v1.md),
[docs/pins/native-artifacts.json](pins/native-artifacts.json) and the final
candidate evidence
[docs/results/2026-12-29-v0.1.0-release-candidate.md](results/2026-12-29-v0.1.0-release-candidate.md).

## Runtime support and verification

- Required CRuby compatibility matrix: `3.4.13` and `4.0.10`; semantic oracle:
  `4.0.10` with `RUBYOPT=--enable-frozen-string-literal`.
- CI runs syntax checks and the full test suite on both matrix versions and the
  oracle.
- The clean-start examples in [docs/examples/README.md](examples/README.md)
  cover profile selection, Priority versus Filter, differing issue formats,
  external custom rules, explanation and retained replay. All recorded example
  and replay outputs were verified byte-identical.

## Known limitations

- Single-issue candidates only; no grouping, planning, execution queues,
  retries, fairness, weighted scoring, issue creation, PR triage or LLM
  fallback.
- Read-only GitHub observation only. Live failure/rate-limit paths are covered
  by recorded fixtures/transport tests; a non-empty native dependency list and
  out-of-scope UNKNOWN handling were verified live on dedicated scratch
  repositories (issue #62).
- YAML configuration uses Dan's bounded safe-data parser subset, not Psych;
  some YAML forms are rejected rather than accepted. JSON is an equivalent
  strict encoding.
- Custom rules are external processes, not a security sandbox. The child
  environment is cleared except for allowlisted names, but the process keeps
  the local user's OS permissions. Native bundles do not ship Ruby.
- Non-default `completed_state_reasons` are rejected fail-closed. Retained
  replay requires the inline snapshot payload and effective policy; custom-rule
  invocation facts are not retained and missing facts fail closed.
- Native artifacts are dynamically linked; a host without the admitted
  OpenSSL 3 libraries cannot run HTTPS-capable artifacts.
- Windows, Linux arm64, macOS x86-64 and other targets are NOT RUN.
- The optional MCP native artifact is NOT RUN: pinned Spinel `355f03cb`
  refuses the pinned `ruby-mcp` surface. MCP is verified only on CRuby legs.
- The Taisan protocol schema and fixtures match upstream pin `482ce118`.
  Live launcher/admission E2E was verified against `482ce118` on CRuby
  4.0.10, CRuby 3.4.13, the frozen-string oracle and the macOS arm64 native
  `dan-selector`, and against Taisan main `3d32c17c` on CRuby 4.0.10 and the
  macOS native `dan-selector`. The earlier local-only `f09179d1` evidence is
  retained as upstream-unverifiable; Linux x86-64 native launcher E2E and the
  CI integration leg without `TAISAN_BIN` remain NOT RUN.
- Release tag creation, GitHub Release publication and asset upload are
  separate maintainer-approved release actions; RubyGems.org publication is
  out of scope for v0.1.0.

## License

Original Dan code and documentation are licensed under **MIT OR
Apache-2.0** (dual licensing; either license at the user's option),
Copyright (c) 2026 TTBC. See `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`,
`THIRD_PARTY.md`, [docs/licensing.md](licensing.md) and `licenses/` for the
vendored Taisan schema and embedded Spinel/mruby runtime notices. The hero
illustration has separate usage terms in `assets/LICENSE.md`.

## Compatibility

Dan is pre-1.0. See
[docs/compatibility-policy.md](compatibility-policy.md) for the 0.x API and
schema compatibility policy.

## Verification evidence

- [v0.1 release packaging, evidence index and checklist](release-v0.1.md)
- [v0.1 release verification results](results/2026-12-26-v0.1-release-evidence.md)
- [Final v0.1.0 release candidate evidence](results/2026-12-29-v0.1.0-release-candidate.md)
- [Native artifacts and clean-runtime results](results/2026-12-26-native-artifacts.md)
- [Release evidence pin](pins/release-v0.1.0.json)
- [Native artifacts pin](pins/native-artifacts.json)
