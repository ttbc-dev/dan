# Result: migrate optional MCP consumer to aot_mcp (issue #98)

Status: **PASS** for the optional MCP CRuby stdio surface against the renamed
`ttbc-dev/aot_mcp` pinned source; **NOT RUN** for native MCP and **NOT RUN**
for renewed Dan native CLI/selector evidence (existing v0.1.1 native evidence
is unchanged and was not rebuilt for this migration).

Issue: #98 — migrate Dan's optional MCP consumer, tests, documentation, pin
record, fixtures and upstream-compatibility lane from `ruby-mcp` / `RubyMCP`
to the renamed `aot_mcp` / `AotMCP` project. This is a downstream migration;
published Dan v0.1.0/v0.1.1 artifacts, release notes, historical pins and
historical results are unchanged. Dan Core remains independent and MCP
remains optional.

## Reproduction

- Date: 2026-12-31 (UTC).
- Host: macOS arm64 (`Darwin 25.6.0 arm64`).
- Dan source: branch `issue-98-agent` at migrated commit
  `e1a197bbbcdf7fb2038992f2f4257dcfabeeed35` (tree
  `25dc57adcb790cd767352ed048b3126b459394f0`), which includes the issue #98
  migration changes, the new pin, and the reviewed lane provenance guard. The
  upstream-compatibility optional-MCP lane was re-run with the provenance
  guard enabled on this clean migrated commit, so `outcome.json` records the
  PASS with `counts_as_new_pass: true` (and `metadata.json` records the same
  source commit/tree), binding the PASS to that migrated commit/tree and its
  reviewed lane implementation. Any later commits
  in this PR are evidence/test/doc updates only and do not change the lane
  implementation, product code or pin.
- Upstream pinned source: `https://github.com/ttbc-dev/aot_mcp` commit
  `3298425be4127a0bd43b8f968291064de041306c` (tree
  `a3157ea26b92652c51e336d3391ac8720bc45b65`, `AotMCP::VERSION == "0.1.1"`),
  extracted read-only to `$HOME/.local/src/aot_mcp-3298425`. Pin record:
  [docs/pins/aot-mcp.json](../../docs/pins/aot-mcp.json).
- Historical pre-rename pin retained unchanged:
  [docs/pins/ruby-mcp.json](../../docs/pins/ruby-mcp.json) at
  `aa67105321418a8180ac6aa0b7017a6b92cb3c18` (`RubyMCP::VERSION == "0.0.0"`).
- Upstream rename references: [ADR 0008](https://github.com/ttbc-dev/aot_mcp/blob/main/docs/decisions/0008-rename-to-aot-mcp.md),
  [rename result](https://github.com/ttbc-dev/aot_mcp/blob/main/docs/results/2026-12-30-aot-mcp-rename.md),
  [repository migration result](https://github.com/ttbc-dev/aot_mcp/blob/main/docs/results/2026-12-30-aot-mcp-repository-migration.md).
  Upstream ships no `RubyMCP` alias or `ruby_mcp` require shim; the unrelated
  published `ruby_mcp` gem is not imported by Dan.
- CRuby toolchains (from `toolchain.json`): `3.4.13`, `4.0.10`, `4.1.0`;
  oracle `4.1.0` with `RUBYOPT=--enable-frozen-string-literal`.
- Official Ruby SDK client pin (harness-only): `87cb94cc67996bfe15186984e58a128848b20f11`.

Exact commands:

```sh
MCPLIB=$HOME/.local/src/aot_mcp-3298425/lib
R3413=$HOME/.local/share/mise/installs/ruby/3.4.13/bin/ruby
R40=$HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby
R41=$HOME/.local/share/mise/installs/ruby/4.1.0/bin/ruby

# Optional MCP adapter + real stdio integration against the renamed pinned source
for R in "$R3413" "$R40" "$R41"; do
  AOT_MCP_LIB=$MCPLIB "$R" -Ilib -Itest \
    -e 'require "test_mcp_adapter"; require "test_mcp_stdio"'
done
RUBYOPT=--enable-frozen-string-literal AOT_MCP_LIB=$MCPLIB "$R41" -Ilib -Itest \
  -e 'require "test_mcp_adapter"; require "test_mcp_stdio"'

# CRuby full suite (syntax separately via rake syntax) on all four legs
AOT_MCP_LIB=$MCPLIB "$R3413" -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'
AOT_MCP_LIB=$MCPLIB "$R40" -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'
AOT_MCP_LIB=$MCPLIB "$R41" -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'
RUBYOPT=--enable-frozen-string-literal AOT_MCP_LIB=$MCPLIB "$R41" -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'

# Missing optional dependency path (no aot_mcp on the load path)
"$R41" -Ilib -Itest -e 'require "test_mcp_adapter"; require "test_mcp_stdio"'

# Clean-runtime fixture session (no RubyGems, inherited env cleared)
for R in "$R3413" "$R40" "$R41"; do
  env -i RUBYLIB=$MCPLIB GITHUB_TOKEN=DAN_SECRET_MARKER_clean_runtime \
    "$R" --disable-gems "$PWD/exe/dan-mcp" < test/fixtures/mcp/session.jsonl
done

# Official Ruby SDK smoke (CRuby 4.1.0)
"$R41" -I $HOME/.local/src/ruby-sdk/lib experiments/mcp/sdk_client_smoke.rb \
  --aot-mcp-lib $MCPLIB

# End-to-end upstream compatibility lane (fetches the exact pinned commit)
experiments/upstream-compat/run_mcp_lane.sh \
  --toolbox "$PWD" --repo "$PWD" --ruby "$R41" \
  --evidence-dir /tmp/dan-issue98-evidence/mcp-lane \
  --dan-commit "$(git rev-parse HEAD)" --dan-tree "$(git rev-parse 'HEAD^{tree}')" \
  --ruby-matrix 3.4.13,4.0.10,4.1.0 \
  --oracle '4.1.0 --enable-frozen-string-literal'
```

## Observations

### Optional MCP CRuby evidence (separate surface)

| Check | Expected | Actual | Result | Evidence |
| --- | --- | --- | --- | --- |
| Optional MCP adapter + stdio integration, CRuby 3.4.13 | 19 runs, 0 failures/errors/skips | 19 runs, 503 assertions, 0 failures, 0 errors, 0 skips | PASS | [optional-mcp-3.4.13.log](2026-12-31-aot-mcp-migration/optional-mcp-3.4.13.log) |
| Optional MCP adapter + stdio integration, CRuby 4.0.10 | same | 19 runs, 503 assertions, 0 failures, 0 errors, 0 skips | PASS | [optional-mcp-4.0.10.log](2026-12-31-aot-mcp-migration/optional-mcp-4.0.10.log) |
| Optional MCP adapter + stdio integration, CRuby 4.1.0 | same | 19 runs, 503 assertions, 0 failures, 0 errors, 0 skips | PASS | [optional-mcp-4.1.0.log](2026-12-31-aot-mcp-migration/optional-mcp-4.1.0.log) |
| Optional MCP adapter + stdio integration, CRuby 4.1.0 frozen oracle | same | 19 runs, 503 assertions, 0 failures, 0 errors, 0 skips | PASS | [optional-mcp-4.1.0-oracle.log](2026-12-31-aot-mcp-migration/optional-mcp-4.1.0-oracle.log) |
| Clean-runtime fixture session (`env -i`, `--disable-gems`), 3.4.13/4.0.10/4.1.0 | 6 JSON-RPC lines, stderr empty, exit 0 | 6 lines, 0-byte stderr, exit 0 on each series | PASS | [clean-runtime-3.4.13.jsonl](2026-12-31-aot-mcp-migration/clean-runtime-3.4.13.jsonl), [clean-runtime-4.0.10.jsonl](2026-12-31-aot-mcp-migration/clean-runtime-4.0.10.jsonl), [clean-runtime-4.1.0.jsonl](2026-12-31-aot-mcp-migration/clean-runtime-4.1.0.jsonl) |
| Official Ruby SDK client interop, CRuby 4.1.0 | all SDK checks true | all checks true; `status: PASS` | PASS | [sdk-smoke-4.1.0.json](2026-12-31-aot-mcp-migration/sdk-smoke-4.1.0.json) |
| Upstream compatibility optional-MCP lane against exact pin | fetch exact commit, run adapter/stdio and clean-runtime stages | `optional-mcp`, `mcp-cruby`, `mcp-cruby-clean-runtime` all PASS for `3298425be4127a0bd43b8f968291064de041306c` | PASS | [mcp-lane.log](2026-12-31-aot-mcp-migration/mcp-lane.log), [outcome.json](2026-12-31-aot-mcp-migration/outcome.json) |
| Missing optional `aot_mcp` library / unrelated `ruby_mcp` isolation | clean failure on `dan-mcp`; no implicit load; stdio integration explicitly skips | focused adapter+stdio: 19 runs, 264 assertions, 0 failures, 4 explicit stdio skips; decoy `ruby_mcp.rb` not loaded and `dan-mcp` fails before frames with exit 1, empty stdout, stderr naming `aot_mcp` | PASS | [optional-mcp-no-lib.log](2026-12-31-aot-mcp-migration/optional-mcp-no-lib.log) |
| Installed gem release smoke (`smoke_distribution.py` gem mode), CRuby 4.1.0 | gem has no runtime MCP dependency; optional MCP absent; `dan-mcp` reports missing `aot_mcp`; all gem smoke checks pass | exit 0; `optional-mcp-absent`, `dan-mcp-optional`, `optional-mcp-not-mandatory` PASS; all package/smoke checks PASS | PASS | [gem-smoke-4.1.0.log](2026-12-31-aot-mcp-migration/gem-smoke-4.1.0.log) |

The lane `outcome.json` records the clean migrated Dan source
`e1a197bbbcdf7fb2038992f2f4257dcfabeeed35` / tree
`25dc57adcb790cd767352ed048b3126b459394f0` with `counts_as_new_pass: true`;
`metadata.json` records the same source commit/tree, aot_mcp pin and
`native_mcp: NOT RUN` (it has no `counts_as_new_pass` field). Native MCP
remains `NOT RUN`. The lane was run locally (no hosted run URL);
`run_mcp_lane.sh` explicitly passes `--counts-as-new-pass` after all three
stages pass, so `run_url` is `null` and the PASS is bound to that migrated tree.
The drift-guard test pins the blob OIDs of the reviewed lane implementation
(`experiments/upstream-compat/run_mcp_lane.sh`), workflow
(`.github/workflows/upstream-compatibility.yml`) and migrated product files;
the aot_mcp pin's repository and commit values are asserted separately by the
pin contract test and the outcome/metadata pin equality checks.

Note on the gem smoke: the live read-only GitHub observation digest changed
since the historical v0.1.1 `docs/pins/distribution-v0.1.1.json` evidence pin,
so the smoke was run with a verification-only expected pin generated outside
the repository from that live summary, following the v0.1.1 distribution
procedure (the committed historical pin was not rewritten).

Evidence binding note on the gem smoke: the committed `gem-smoke-4.1.0.log`
records `source_commit=96613effa6121e89a7cc4f5378505252b68f7474`, a migrated
issue #98 branch commit rather than the review tree `e1a197bb`. The
gem/product code is unchanged between `96613ef` and `e1a197bb`:
`git diff --stat 96613ef..e1a197bb -- exe/dan-mcp lib/dan/adapters/mcp.rb
dan.gemspec experiments/release/smoke_distribution.py docs/pins/aot-mcp.json`
is empty, and the blob OIDs for those paths match in both trees. This log is
bound to the migrated commit and covers that unchanged gem/smoke code.

### CRuby broad regression (not native evidence)

| Check | Expected | Actual | Result | Evidence |
| --- | --- | --- | --- | --- |
| Syntax check (all shipped Ruby files) | all `Syntax OK` | all clean | PASS | [syntax.log](2026-12-31-aot-mcp-migration/syntax.log) |
| Python syntax check (`python3 -m py_compile experiments/release/smoke_distribution.py experiments/upstream-compat/upstream_compat.py`) | clean compile, exit 0 | exit 0, no output (recorded in syntax log) | PASS | [syntax.log](2026-12-31-aot-mcp-migration/syntax.log) |
| Shell syntax check (`bash -n experiments/upstream-compat/run_mcp_lane.sh`) | exit 0 | exit 0, no output (recorded in syntax log) | PASS | [syntax.log](2026-12-31-aot-mcp-migration/syntax.log) |
| Full CRuby suite, 3.4.13 / 4.0.10 / 4.1.0 / 4.1.0 frozen oracle | 0 failures/errors | 756 runs, 13654 assertions, 0 failures, 0 errors, 7 skips on each leg | PASS | [full-3.4.13.log](2026-12-31-aot-mcp-migration/full-3.4.13.log), [full-4.0.10.log](2026-12-31-aot-mcp-migration/full-4.0.10.log), [full-4.1.0.log](2026-12-31-aot-mcp-migration/full-4.1.0.log), [full-4.1.0-oracle.log](2026-12-31-aot-mcp-migration/full-4.1.0-oracle.log) |

The committed `full-*.log` files were all regenerated on the post-review-fix
tree with the three added provenance-guard/evidence tests included: 756 runs,
13654 assertions, 0 failures, 0 errors and 7 skips on each of the four legs
(CRuby 3.4.13, 4.0.10, 4.1.0 and 4.1.0 frozen oracle).

### Dan native CLI/selector and native MCP evidence boundaries

| Surface | Result | Note |
| --- | --- | --- |
| Dan native CLI/selector (`macos-arm64` / `linux-x86_64` artifacts) | NOT RUN | Issue #98 did not rebuild or re-verify native artifacts; v0.1.1 native CLI/selector evidence is unchanged and not claimed as renewed by this migration. |
| Optional MCP native artifact (`exe/dan-mcp` under pinned Spinel) | NOT RUN | No native MCP artifact was built or verified for `aot_mcp`; MCP remains optional and native MCP is not claimed as PASS. |
| Native MCP promotion | Not claimed | The optional MCP PASS above is CRuby stdio evidence only. |

## Migration summary

- Active adapter/entry point use `AotMCP::Server` and `require "aot_mcp"`;
  `lib/dan/adapters/mcp.rb` and `exe/dan-mcp` contain no legacy names.
- `test/test_mcp_stdio.rb` / `test/test_mcp_adapter.rb` / SDK smoke use
  `AOT_MCP_LIB` and require `lib/aot_mcp.rb`; invalid or legacy
  `ruby_mcp.rb`-only directories fail explicitly instead of skipping.
- New pin record `docs/pins/aot-mcp.json` pins exact commit
  `3298425be4127a0bd43b8f968291064de041306c` at canonical
  `https://github.com/ttbc-dev/aot_mcp`; historical
  `docs/pins/ruby-mcp.json` remains immutable.
- Upstream compatibility workflow/lane reads the new pin, fetches
  `https://github.com/ttbc-dev/aot_mcp.git`, checks `lib/aot_mcp.rb` and runs
  with `AOT_MCP_LIB`.
- Active docs/README/THIRD_PARTY/compatibility policy/technical spec and new
  pin references use canonical `aot_mcp` naming/repository URLs. The historical
  sanitized GitHub fixtures (`rest-issue-not-planned.json` with its pre-rename
  `ruby_mcp` repository_url and `graphql-closed-reasons.json` with its
  `ruby_mcp` alias key) are preserved unchanged so the immutable ruby-mcp pin,
  audit evidence and historical source-manifest hashes remain valid;
  `docs/pins/aot-mcp.json` documents that historical fixture capture.
  Historical v0.1.0/v0.1.1 release notes, evidence, pins and released artifacts
  are unchanged.
- Dan Core/CLI/selector remain independent; `require "dan"` loads neither
  `aot_mcp`, the MCP adapter nor the unrelated `ruby_mcp` gem, and the gem has
  no runtime dependency on either.
