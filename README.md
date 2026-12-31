# Dan

![Dan hero illustration](assets/dan-hero.png)

**Dan is a deterministic, read-only Work Selection Engine.**

Dan selects actionable issues from a backlog according to explicit policy and
returns an ordered list of single-issue candidates with explainable decisions.
It is read-only: Dan never mutates issues, authorizes execution or manages a
development queue.

- **Explicit policy drives selection.** Repository policy defines standing
  rules; named profiles and invocation overrides define the Filter and
  Priority.
- **Readiness and Priority are separate concepts.** Readiness, dependencies,
  availability and eligibility decide whether an issue can be selected;
  Priority only ranks issues that already passed every gate and can never
  bypass one.
- **No LLM is required.** All mandatory selection paths work without an LLM.
- **Candidates are explainable, not execution authority.** Dan returns
  candidates and recorded reasons rather than authorizing or executing work.
- **Ruby and native executables.** Dan is built in Ruby and can be compiled
  into native executables using Spinel.

Version `0.1.2` implements the deterministic selection Core, versioned schemas,
strict configuration and policy resolution, built-in and external-process
custom readiness rules, dependency extraction and graph resolution,
availability, deterministic priority and ranking, immutable selection records
with offline replay, read-only GitHub observation, the CLI, the bounded Taisan
selector executable and the optional `aot_mcp` MCP adapter. It supports CRuby
`3.4.x`, `4.0.x` and `4.1.x` and keeps the frozen `dan.*/v1` contracts and
selection semantics of v0.1.0 and v0.1.1 unchanged.

[Quick Start](#quick-start) · [Configuration](#configuration-and-policy) ·
[Taisan integration](#taisan-integration) · [Limitations](#supported-platforms-and-known-limitations) ·
[Specs and evidence](#detailed-specifications-and-evidence)

> Release notes: [v0.1.2](docs/release-notes-v0.1.2.md),
> [v0.1.1](docs/release-notes-v0.1.1.md) and
> [v0.1.0](docs/release-notes-v0.1.0.md). Downloadable artifacts are published
> on [GitHub Releases](https://github.com/ttbc-dev/dan/releases) (latest:
> [releases/latest](https://github.com/ttbc-dev/dan/releases/latest)).
> v0.1.2 release verification is tracked in the non-shipped release checklist
> and publication approval record; v0.1.0 and v0.1.1 packaging and evidence
> remain in their historical release documents.

## Key capabilities

- **Deterministic selection pipeline.** Scope (standing exclusions plus
  Filter), Readiness, dependency resolution, availability and Priority are
  evaluated in a fixed order over an immutable snapshot. A valid selection,
  including a valid-empty selection, emits a canonical
  `dan.selection-record/v1` document with a semantic digest; repeated runs are
  byte-identical.
- **Strict configuration and policy.** `dan.config/v1` separates the
  non-overridable `repository_policy` from `selection_profiles`. Filter selects
  scope and Priority ranks candidates. Whole-field invocation overrides record
  their origin, and malformed input fails closed.
- **Readiness rules.** Five built-in rules cover required and non-empty
  sections, required labels, resolved checklists and recorded decisions over a
  bounded Markdown subset. Custom rules run as explicit external processes
  speaking the bounded `dan.rule/v1` JSON protocol. `FAIL` and `UNKNOWN` never
  become Ready, and `SKIP` is not `PASS`.
- **Dependencies and availability.** GitHub-native dependency records and
  configurable Markdown sections normalize into one dependency graph resolved
  deterministically, including cycles and unknown evidence. Availability
  checks issue state, in-flight pull request facts and caller-supplied
  exclusions.
- **Priority and ranking.** Ordered first-match rules assign tiers, followed
  by deterministic sort (`created_at` or identity) and a canonical identity
  tiebreaker. Ranking is bounded to 1–32 candidates.
- **Explain and replay.** `dan explain` shows one issue's selection evidence;
  `dan replay` reproduces a retained selection record offline without
  refreshing the snapshot or rerunning external rules.
- **Read-only GitHub observation.** The Ruby adapter observes GitHub through
  REST GETs and fixed read-only GraphQL queries using an explicitly supplied
  credential. It never mutates a tracker.
- **Interfaces.** A frozen CLI grammar, the bounded Taisan selector executable
  and an optional stdio MCP adapter all route through the same Core.

## Installation

### Native executable (recommended)

Prebuilt native bundles are the recommended installation for end users.
Download the archive for your platform from the
[latest GitHub Release](https://github.com/ttbc-dev/dan/releases/latest),
verify `SHA256SUMS`, extract it and run the commands below using the archive
filename you downloaded. They require **no Ruby runtime** and include `dan`,
`dan-selector`, the frozen `schemas/` directory, license/third-party notices
and the user documentation.

```sh
# macOS arm64 (use the dan-v*-macos-arm64.tar.gz you downloaded)
ARCHIVE=$(basename "$(ls -t dan-v*-macos-arm64.tar.gz | head -n 1)")
mkdir -p ~/dan && tar -xzf "$ARCHIVE" -C ~/dan
"$HOME/dan/$(basename "$ARCHIVE" .tar.gz)/dan" version

# Linux x86-64 (use the dan-v*-linux-x86_64.tar.gz you downloaded)
ARCHIVE=$(basename "$(ls -t dan-v*-linux-x86_64.tar.gz | head -n 1)")
mkdir -p ~/dan && tar -xzf "$ARCHIVE" -C ~/dan
"$HOME/dan/$(basename "$ARCHIVE" .tar.gz)/dan" version
```

Verified targets are **macOS arm64** and **Linux x86-64** only. The binaries
are built with the pinned Spinel compiler (`2026.11.29`, commit
`355f03cb3c2b2fa2ce345dce8986419a0e8b815d`), are AOT-distributed and
dynamically linked to platform system libraries plus OpenSSL 3 for HTTPS/TLS
(a host without the admitted OpenSSL 3 libraries cannot run HTTPS-capable
artifacts). Packaging, hashes and the dynamic-library policy are documented
in [docs/native-artifacts-v1.md](docs/native-artifacts-v1.md) and
[docs/native-artifacts-v0.1-user.md](docs/native-artifacts-v0.1-user.md).

To build a native bundle from a source checkout instead, use the pinned
Spinel binary and the release builder:

```sh
experiments/release/build_native_distribution.sh \
  --spinel /path/to/spinel-2026.11.29/bin/spinel \
  --outdir /tmp/dan-native
```

### Ruby gem (local install)

The same CLI is available as a Ruby gem for CRuby **3.4.x, 4.0.x or 4.1.x**
(tested: CRuby `3.4.13`, `4.0.10` and `4.1.0`; see `toolchain.json`). The gem
requires `>= 3.4, < 4.2` and has no runtime gem dependencies. It is
distributed as a release asset (no RubyGems.org publication has been made).
Download the `dan-<version>.gem` asset and `SHA256SUMS` from the
[latest GitHub Release](https://github.com/ttbc-dev/dan/releases/latest), then
install the downloaded file:

```sh
GEM_FILE=$(basename "$(ls -t dan-*.gem | head -n 1)")
gem install --local "$GEM_FILE"
dan version
dan help
```

`dan` and `dan-selector` work with the installed gem. The optional
`dan-mcp` entry point requires the pinned `aot_mcp` library on the load
path; it is not required by Core, the CLI or the selector.

### Build from source (development)

Clone the repository and install only the development tools (`rake` and
`minitest`):

```sh
git clone https://github.com/ttbc-dev/dan.git
cd dan
bundle install

ruby exe/dan version
ruby exe/dan help
```

Run the development checks:

```sh
bundle exec rake          # syntax check + minitest suite
bundle exec rake syntax
bundle exec rake test
```

CI runs `bundle exec rake check` on CRuby `3.4.13`, `4.0.10` and `4.1.0`,
plus a stable-name `oracle (frozen-string-literal)` job on CRuby `4.1.0` with
`RUBYOPT=--enable-frozen-string-literal` (its version is printed in the job
log).

## Quick start

The repository includes a clean-start example with no network access,
credentials, LLM or MCP required. From a source checkout run the commands
below; with an installed native binary or gem, substitute `dan` for
`ruby exe/dan` (the example files are in the source checkout under
`docs/examples/`).

```sh
ruby exe/dan validate-config --config docs/examples/selection/config.yaml

ruby exe/dan select --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile milestone
```

The `milestone` profile returns the ordered candidates `I_crit`, `I_feat` and
`I_ready_dep`. The output is one canonical `dan.selection-record/v1` JSON
document containing candidates, per-issue evaluations and reasons, coverage and
a semantic digest.

Try other profiles, inspect a non-selected issue, and replay a retained record:

```sh
ruby exe/dan select --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile bug-fix

ruby exe/dan explain --issue acme/widgets#108 \
  --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile open-ended

TMP=$(mktemp -d)
ruby exe/dan select --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile open-ended \
  --sidecar "$TMP/selection-record.json" > "$TMP/select.json"
ruby exe/dan replay --record "$TMP/selection-record.json" > "$TMP/replay.json"
cmp "$TMP/select.json" "$TMP/replay.json"
```

More examples cover a different issue format and a working external custom rule
in [docs/examples/README.md](https://github.com/ttbc-dev/dan/blob/main/docs/examples/README.md).

## Configuration and policy

A `dan.config/v1` document has two parts:

- `repository_policy` — standing exclusions, mandatory readiness rules,
  dependency extraction strategies and completion reasons, availability policy
  and custom-rule registrations. Invocation overrides cannot replace it.
- `selection_profiles` — named pairs of **Filter** (which issues are in scope)
  and **Priority** (rank order within the eligible candidates).

```yaml
schema: dan.config/v1
repository_policy:
  exclusions:
    labels:
      - status:blocked
    issues: []
  readiness:
    allow_empty: false
    rules:
      - type: builtin/required_section
        version: 1
        params:
          section: Acceptance Criteria
        when: ~
  dependencies:
    strategies:
      - type: github_native
      - type: markdown_section
        section: Dependencies
        absent: unknown
    completed_state_reasons:
      - completed
  availability:
    selectable_states:
      - open
  custom_rules: []
selection_profiles:
  milestone:
    filter:
      milestone: v0.5
    priority:
      rules:
        - when:
            label: severity:critical
        - when:
            milestone: v0.5
      order_by:
        field: created_at
        direction: asc
```

Configuration accepts strict JSON or a bounded safe-data YAML subset (not
Psych). Priority rules are evaluated in order and the first definite match
assigns the tier; an explicit priority rule never bypasses a selection gate.
The complete executable example, including a custom-rule registration, is
[docs/dan.config.example.yaml](https://github.com/ttbc-dev/dan/blob/main/docs/dan.config.example.yaml).

## Taisan integration

Dan's primary consumer is the Taisan Selector. The bounded entry point
`exe/dan-selector` speaks Taisan Selector Protocol v1:

```sh
ruby exe/dan-selector --policy POLICY.json --snapshot SNAPSHOT.json \
  --sidecar RECORD.json < request.json
```

It reads one bounded JSON request through EOF, resolves `policy_revision`
through the configured `dan.selector-policy/v1` registry, runs the shared
selection Core within the monotonic request deadline, emits one response on
stdout and retains the full selection record in the caller-configured sidecar.
Dan emits single-issue candidates only; Taisan owns candidate acceptance,
queues, execution authorization, deduplication and revalidation.

Contracts: [docs/taisan-selector-v1.md](docs/taisan-selector-v1.md) and
[docs/taisan-wire-mapping-v1.md](docs/taisan-wire-mapping-v1.md).

## Optional MCP interface

The optional read-only stdio entry point `exe/dan-mcp` exposes `dan.select`,
`dan.explain` and `dan.validate_config` over the same Core. It works when the
pinned `aot_mcp` v0.1.1 library (commit `3298425`, see
[docs/pins/aot-mcp.json](https://github.com/ttbc-dev/dan/blob/main/docs/pins/aot-mcp.json)) is on the load path.
Upstream [`aot_mcp`](https://github.com/ttbc-dev/aot_mcp) v0.1.1 is published
as a GitHub Release (tag `v0.1.1` at the pinned commit) and as the `aot_mcp`
`0.1.1` gem on RubyGems.org; Dan keeps the pinned commit and never bundles or
vendors it.

```sh
RUBYLIB=/path/to/aot_mcp/lib ruby exe/dan-mcp
```

MCP is optional and is not required by `require "dan"`, the CLI or the Taisan
selector. The unrelated published `ruby_mcp` gem is not imported and upstream
ships no `RubyMCP` alias or `ruby_mcp` require shim; the historical pre-rename
pin remains at
[docs/pins/ruby-mcp.json](https://github.com/ttbc-dev/dan/blob/main/docs/pins/ruby-mcp.json).
Default `dan.select` output omits the raw snapshot payload
(`snapshot.payload` is `null` with a derived `snapshot_ref`);
`include_snapshot: true` is the explicit opt-in. CRuby legs with the pinned
library are verified; the native MCP artifact is **NOT RUN** and no native MCP
PASS is claimed for `aot_mcp`. Contract:
[docs/mcp-v1.md](docs/mcp-v1.md).

## Supported platforms and known limitations

| Surface | Verified | NOT RUN |
| --- | --- | --- |
| CRuby | `3.4.13`, `4.0.10`, `4.1.0`; `4.1.0` frozen-string-literal oracle | Ruby series outside 3.4.x/4.0.x/4.1.x |
| Native executables | `macos-arm64`, `linux-x86_64` | Windows, Linux arm64, macOS x86-64, other targets |
| Optional MCP | CRuby with pinned `aot_mcp` commit `3298425` | Native MCP artifact |
| Taisan live launcher/admission | Taisan `482ce118` on CRuby 4.0.10, 3.4.13, frozen oracle and macOS native `dan-selector`; Taisan main `3d32c17c` on CRuby 4.0.10 and macOS native `dan-selector` (historical local-only `f09179d1` evidence retained as upstream-unverifiable) | Linux x86-64 native launcher/admission E2E; CI integration leg without `TAISAN_BIN` |

Known v0.1 limitations:

- Single-issue candidates only. No grouping, planning, execution management,
  fairness, weighted scoring, issue creation, PR triage or LLM fallback.
- Read-only GitHub observation only: no tracker mutation, proxy/redirect
  following or connection pooling. Live failure and rate-limit statuses are
  covered by fixtures/transport tests; a non-empty native dependency list and
  out-of-scope UNKNOWN handling were verified live on dedicated scratch
  repositories (issue #62).
- YAML configuration uses a bounded safe parser subset; multiline quoted
  scalars, `%YAML`/`%TAG` directives and some flow forms are rejected rather
  than accepted. JSON is an equivalent strict encoding.
- Custom rules are external processes, **not a security sandbox**. The host
  clears the child environment and forwards only allowlisted non-credential
  names, but the process keeps the local user's OS permissions. A native
  bundle does not ship Ruby; a custom rule supplies its own executable or
  runtime.
- Non-default `repository_policy.dependencies.completed_state_reasons` are
  rejected fail-closed. The retained effective policy is bounded to 16 KiB.
- Offline replay requires the retained inline snapshot payload and effective
  policy. Facts passed only to custom rules are invocation inputs and are not
  retained; CLI replay fails closed when such facts are required.
- Native artifacts are dynamically linked to the platform system libraries
  plus OpenSSL 3; a host without the admitted OpenSSL 3 libraries cannot run
  HTTPS-capable artifacts.
- Linux x86-64 native Taisan launcher/admission E2E is **NOT RUN**; native
  wire/sidecar parity is verified. CRuby 4.1 is supported from v0.1.1;
  optional native MCP remains **NOT RUN**.

## Detailed specifications and evidence

- [Release notes for v0.1.2](docs/release-notes-v0.1.2.md)
- [Release notes for v0.1.1](docs/release-notes-v0.1.1.md)
- [Release notes for v0.1.0](docs/release-notes-v0.1.0.md)
- [Versioning and 0.x compatibility policy](docs/compatibility-policy.md)
- [Product specification v0.1](docs/dan-v0.1-product-spec.md)
- [Technical specification v0.1](docs/technical-spec-v0.1.md)
- [CLI contract v1](docs/cli-v1.md)
- [Configuration example](https://github.com/ttbc-dev/dan/blob/main/docs/dan.config.example.yaml)
- [Clean-start examples](https://github.com/ttbc-dev/dan/blob/main/docs/examples/README.md)
- [Taisan selector executable](docs/taisan-selector-v1.md)
- [Taisan wire mapping](docs/taisan-wire-mapping-v1.md)
- [Optional MCP contract](docs/mcp-v1.md)
- [Native artifacts contract](docs/native-artifacts-v1.md)
- [Selection service and record/replay](docs/selection-service-v1.md)
- [v0.1.2 release checklist and verification plan](https://github.com/ttbc-dev/dan/blob/main/docs/release-v0.1.2.md)
- [v0.1.2 distribution procedure](https://github.com/ttbc-dev/dan/blob/main/docs/distribution-v0.1.2.md)
- [v0.1.1 release checklist and verification plan](https://github.com/ttbc-dev/dan/blob/main/docs/release-v0.1.1.md)
- [v0.1.1 distribution procedure](https://github.com/ttbc-dev/dan/blob/main/docs/distribution-v0.1.1.md)
- [v0.1.0 release packaging, evidence index and checklist](https://github.com/ttbc-dev/dan/blob/main/docs/release-v0.1.md)
- [v0.1 release verification results](https://github.com/ttbc-dev/dan/blob/main/docs/results/2026-12-26-v0.1-release-evidence.md)
- [Native artifact and clean-runtime results](https://github.com/ttbc-dev/dan/blob/main/docs/results/2026-12-26-native-artifacts.md)
- [GitHub observation contract](docs/github-observation-v1.md)
- [Licensing and third-party notices](docs/licensing.md)
- [Pre-publication audit addendum](https://github.com/ttbc-dev/dan/blob/main/docs/results/2026-12-29-pre-publication-audit-addendum.md)

## License

Original Dan code and documentation are licensed under **MIT OR
Apache-2.0** (dual licensing; either license at the user's option),
Copyright (c) 2026 TTBC. See [LICENSE-MIT](LICENSE-MIT),
[LICENSE-APACHE](LICENSE-APACHE), [NOTICE](NOTICE),
[THIRD_PARTY.md](THIRD_PARTY.md) and [docs/licensing.md](docs/licensing.md).

Third-party components keep their own terms: the vendored Taisan selector
protocol schema is MIT OR Apache-2.0 (see `licenses/taisan-*.txt`), and the
native executables embed Spinel and mruby-derived runtime code with the
notices in `licenses/`. OpenSSL 3 is an external host dynamic dependency,
not bundled. The hero illustration has separate usage terms in
[assets/LICENSE.md](https://github.com/ttbc-dev/dan/blob/main/assets/LICENSE.md).

The Ruby gem ships only user-facing code, contracts and legal/notice files;
internal audit reports, pins and reproducibility evidence remain in the
source tree.
