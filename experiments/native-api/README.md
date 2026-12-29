# experiments/native-api

M0 probes for Dan-specific native API capabilities (issue #5). Each probe is a
self-contained program that exercises one capability the Dan implementation
will depend on, prints deterministic `check <id>: <PASS|FAIL|NOT RUN>` lines,
and exits 0 when every check it ran passed. Probe outputs are evidence: the
same sources run under CRuby 3.4.13, CRuby 4.0.10, CRuby 4.1.0, the 4.1.0
frozen-string oracle, and a binary compiled by the pinned Spinel, on both
target OSes.

Nothing in `lib/` may depend on anything here. When a probe proves a behavior
Dan needs, the behavior lands in `lib/` via its own issue as reviewed
implementation.

## Layout

```text
probes/            one program per capability area
tools/rule_tool.rb  spawned helper used by the spawn/pipe/deadline probes;
                    doubles as a minimal dan.rule/v1-shaped external rule
run_probes.sh       driver: runs one runtime leg, writes logs, prints a table
```

## Driver

```sh
# one leg per invocation; logs land in <outdir>/<leg>/
experiments/native-api/run_probes.sh --leg cruby34 --outdir docs/results/<dir>
experiments/native-api/run_probes.sh --leg cruby40 --outdir docs/results/<dir>
experiments/native-api/run_probes.sh --leg cruby41 --outdir docs/results/<dir>
experiments/native-api/run_probes.sh --leg oracle  --outdir docs/results/<dir>
experiments/native-api/run_probes.sh --leg spinel --outdir docs/results/<dir>
```

Runtime resolution (all overridable in the environment):

| leg      | runtime |
| ---      | --- |
| cruby34  | `RUBY34` (default: mise `ruby/3.4.13/bin/ruby`) |
| cruby40  | `RUBY40` (default: mise `ruby/4.0.10/bin/ruby`) |
| cruby41  | `RUBY41` (default: mise `ruby/4.1.0/bin/ruby`) |
| oracle   | `RUBY41` + `RUBYOPT=--enable-frozen-string-literal` |
| spinel   | `SPINEL` (default: `$HOME/.local/spinel-2026.11.29/bin/spinel` — the pinned compiler, never the ambient PATH one) |

The spawned tool argv is handed to probes through `DAN_RULE_ARGV` as a
`\x1f`-joined vector: for CRuby legs it is `<ruby> tools/rule_tool.rb`; for
the spinel leg it is the compiled `rule_tool` binary. A probe without
`DAN_RULE_ARGV` in its environment reports spawn-dependent checks NOT RUN.

Known constraint inherited from the pin (recorded, not worked around in
production code): Spinel `355f03cb` carries the ruby-mcp R01 `Set#select`
dispatch defect — probes avoid that dispatch shape.
