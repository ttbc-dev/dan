# Dan

Dan is a deterministic, read-only **Work Selection Engine**. It returns an ordered
list of single-issue candidates plus explainable decisions; it neither authorizes
work nor mutates issues.

This repository contains **Dan v0.1 (`0.1.0`)**: the deterministic selection
Core, versioned schemas, strict configuration and policy resolution, built-in
and external-process custom readiness rules, dependency extraction and graph
resolution, availability, ordered priority/ranking, immutable selection
records with retained-snapshot replay, read-only GitHub observation, the CLI,
the bounded Taisan selector executable and the optional ruby-mcp adapter.
Mandatory selection works without an LLM, grouping, fairness, execution
management or network access inside Core.

- Clean-start examples: [docs/examples/README.md](docs/examples/README.md)
- Release packaging, evidence index and checklist:
  [docs/release-v0.1.md](docs/release-v0.1.md)
- Release verification results:
  [docs/results/2026-12-26-v0.1-release-evidence.md](docs/results/2026-12-26-v0.1-release-evidence.md)
- Technical specification: [docs/technical-spec-v0.1.md](docs/technical-spec-v0.1.md)

## Requirements

- CRuby **3.4.x or 4.0.x** (minimum supported series: 3.4; see `toolchain.json`).
  Daily development uses **CRuby 4.0.10** (`.ruby-version`).
- Bundler (`gem install bundler` if your Ruby does not ship it).

## Development commands

```bash
# install dependencies (rake + minitest only; Dan has no runtime dependencies)
bundle install

# run every required check: syntax-check all files, then the test suite
bundle exec rake            # same as `bundle exec rake check`
bundle exec rake syntax     # ruby -c over lib/, exe/, test/
bundle exec rake test       # minitest suite

# language-level semantic oracle: run the suite under CRuby 4.0.10
# with frozen string literals enabled (toolchain.json "oracle")
RUBYOPT="--enable-frozen-string-literal" bundle exec rake test

# CLI smoke
ruby exe/dan version
ruby exe/dan help
```

A clean checkout must run `bundle exec rake` successfully on **both** CRuby
3.4.x and 4.0.x — this is what CI enforces. Loading `lib/dan` performs no
network access, reads no credentials, and does not touch MCP.

## Toolchain pins

`toolchain.json` (`dan.toolchain/v1`) is the machine-readable record of:

- the development/oracle CRuby version and the `--enable-frozen-string-literal`
  oracle flag,
- the exact patch versions in the 3.4.x/4.0.x compatibility matrix (kept in sync
  with the CI matrix),
- the pinned Spinel compiler (tag `2026.11.29`, commit
  `355f03cb3c2b2fa2ce345dce8986419a0e8b815d`), recorded independently of the
  Ruby pins with source and target metadata.

Native compilation with the pinned Spinel is verified on **macOS arm64**
and **Linux x86-64**: artifacts, build logs, exact SHA256 hashes,
dynamic-library policy, clean-runtime parity and live GitHub smoke evidence
are recorded in
[docs/results/2026-12-26-native-artifacts.md](docs/results/2026-12-26-native-artifacts.md)
and pinned in [docs/pins/native-artifacts.json](docs/pins/native-artifacts.json).
The native artifacts ship the frozen `schemas/` beside their executables and
need no Ruby runtime; approved dynamic libraries are the platform system
libraries plus OpenSSL 3 for HTTPS/TLS, documented there.
Other targets (Windows, Linux arm64, macOS x86-64) and other unrun checks are
**NOT RUN**, never PASS. Known v0.1 limitations include non-default
`completed_state_reasons` being rejected fail-closed, bounded YAML subset
config, non-sandbox custom rules, and retained replay requiring the inline
snapshot/effective policy (custom-rule facts are invocation inputs); see
[docs/release-v0.1.md](docs/release-v0.1.md). The optional MCP adapter does
not block v0.1 and its native artifact is NOT RUN.

The optional ruby-mcp MCP consumer pin is recorded separately in
[docs/pins/ruby-mcp.json](docs/pins/ruby-mcp.json); the MCP adapter remains
optional and does not make ruby-mcp a Dan runtime dependency.

## Layout

```text
exe/dan            CLI executable entry point
exe/dan-selector   bounded Taisan selector executable (docs/taisan-selector-v1.md)
exe/dan-mcp        optional ruby-mcp stdio MCP entry point (docs/mcp-v1.md)
lib/dan.rb         Core entry point (requires every module below)
lib/dan/
  domain.rb        IssueRef, Issue, Snapshot, DependencyEdge, decisions
  policy.rb        strict config schema, merging, predicate evaluator
  policy/data_source.rb, policy/yaml_parser.rb  strict bounded JSON/YAML safe-data decoders
  eligibility.rb   standing exclusions + Filter eligibility gate
  readiness/       engine, builtin rules, bounded Markdown contract, custom adapter
  dependency.rb    extraction strategies + deterministic resolver
  availability.rb  closed/in-flight/caller exclusion checks
  priority.rb      ordered rules, stable sort
  selection.rb     immutable pipeline and records
  adapters.rb      github source, snapshot file, custom-rule host, optional mcp
  adapters/mcp.rb  optional ruby-mcp consumer adapter (not loaded by require "dan")
  cli.rb           command dispatch and rendering
  cli/options.rb   pure frozen CLI argv grammar (docs/cli-v1.md)
  taisan/          Taisan protocol v1 wire mapping and selector semantics
  adapters/taisan_selector.rb  bounded selector executable boundary
test/              minitest suite + fixtures
toolchain.json     machine-readable toolchain manifest
```

Core code is explicit Ruby: no `eval`/`exec`-family or `send`-family dynamic
dispatch, `method_missing`, `define_method`, `const_missing`, `binding`, or
`RUBY_ENGINE`/`RUBY_VERSION` runtime branching, and no `Hash#inspect`
serialization (enforced by `test/test_bootstrap.rb`, including evasion-form
coverage).

## CI

`.github/workflows/ci.yml` runs syntax checks and the test suite on the CRuby
3.4.x/4.0.x matrix plus a 4.0.10 frozen-string-literal oracle leg. While the
repository is private, jobs run on Blacksmith runners; when public, on standard
GitHub-hosted runners — the runner is selected from repository visibility.

## CLI

Frozen grammar, JSON stream contract and exit taxonomy: [docs/cli-v1.md](docs/cli-v1.md).

## Taisan selector executable

The bounded Taisan Selector Protocol v1 entry point is `exe/dan-selector`:

```bash
ruby exe/dan-selector --policy POLICY.json --snapshot SNAPSHOT.json \
  --sidecar RECORD.json < request.json
```

It reads one bounded JSON request through EOF, resolves `policy_revision`
through the configured `dan.selector-policy/v1` registry, runs the shared
selection Core within the monotonic request deadline, emits one pinned-schema
style response on stdout and retains the full selection record only in the
caller-configured sidecar. Contract: [docs/taisan-selector-v1.md](docs/taisan-selector-v1.md).

```bash
ruby exe/dan select --snapshot test/fixtures/selection/backlog.json \
  --config test/fixtures/selection/config.json --profile milestone --max-candidates 2
ruby exe/dan explain --issue acme/widgets#101 \
  --snapshot test/fixtures/selection/backlog.json --config test/fixtures/selection/config.json --profile milestone
ruby exe/dan replay --record /tmp/selection-record.json
ruby exe/dan validate-config --config docs/dan.config.example.yaml
```

| Code | Meaning |
| --- | --- |
| 0 | success (including a valid-empty selection) |
| 64 | usage error / unknown command |
| 65 | invalid configuration or policy |
| 66 | source/data failure (snapshot, coverage, scope, issue address) |
| 67 | invalid retained record |
| 69 | rule evaluation unknown (top-level mandatory predicate) |
| 70 | internal error |
| 74 | sidecar IO failure |
| 76 | incompatible protocol / schema version |
| 77 | replay digest mismatch |

## Optional MCP interface (ruby-mcp)

The optional read-only MCP stdio entry point is `exe/dan-mcp`; its tool
contract, input schemas, error doc and redaction defaults are frozen in
[docs/mcp-v1.md](docs/mcp-v1.md). It exposes `dan.select`, `dan.explain` and
`dan.validate_config` over the same Core and works only when the pinned
`ruby-mcp` library is on the load path (see `docs/pins/ruby-mcp.json`):

```bash
RUBYLIB=/path/to/ruby-mcp/lib ruby exe/dan-mcp
```

Loading `lib/dan`, the CLI and the Taisan selector never require ruby-mcp.
Default `dan.select` output omits the raw snapshot payload (`snapshot.payload`
is `null` with a derived `snapshot_ref`); `include_snapshot: true` is the
explicit opt-in, and credentials/environment variables are never echoed.

## License

MIT — see [LICENSE](LICENSE).
