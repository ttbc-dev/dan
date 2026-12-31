# Dan MCP Consumer Contract v1 (optional, stdio)

Status: **Frozen for the optional M5 adapter by the issue #22 PR**
(technical-spec §11, D-02). Mandatory v0.1 surfaces remain the CLI
([docs/cli-v1.md](cli-v1.md)) and Taisan selector. This adapter is optional and
never changes Core selection, readiness, ranking, record, CLI or Taisan
semantics.

## Dependency and entry point

Dan consumes `aot_mcp` (renamed from `ruby-mcp` by upstream issue #124) as a
library from a separate optional stdio entry point, `exe/dan-mcp`.
`require "dan"`, the CLI and the Taisan selector never require or load
`aot_mcp` or the unrelated published `ruby_mcp` gem; if `aot_mcp` is
unavailable only `dan-mcp` fails, before any MCP frame is read or written,
with a message on stderr, empty stdout and exit 1.

Verified library pin: [docs/pins/aot-mcp.json](pins/aot-mcp.json) records
`ttbc-dev/aot_mcp` commit `3298425be4127a0bd43b8f968291064de041306c`,
protocol revision `2025-11-25`, and the verified API surface
(`AotMCP::Server.new(server_info:, instructions:)`, `#register(declaration,
handler)`, `#seal`, `#serve_stdio`). The gate was verified before the optional
adapter implementation: `ruby-mcp #31` (Ruby 3.4+/4.0.10 migration) is closed,
and all M1 (9/9) and M2 (9/9) issues, including the M2-H gate #47, are closed.
For Dan's CRuby 4.1 migration (issue #72), the pre-rename public pinned revision
`aa67105` was verified on CRuby 3.4.13, 4.0.10, 4.1.0 and the 4.1.0
frozen-string oracle, and the historical `ruby-mcp #103` tracking issue has no
effect on the pinned commit. Upstream renamed the project and public API to
`aot_mcp` / `AotMCP` at the pinned commit; no `RubyMCP` alias or `ruby_mcp`
require shim is shipped because the unrelated published `ruby_mcp` gem owns
those names. Dan pins the exact commit it consumes and never vendors or copies
the M0 echo slice. Historical pre-rename pins and evidence remain in
[docs/pins/ruby-mcp.json](pins/ruby-mcp.json) and are not rewritten.

Upstream `aot_mcp` v0.1.1 is published as a GitHub Release (tag `v0.1.1` at
the pinned commit `3298425`) and as the `aot_mcp` `0.1.1` gem on RubyGems.org.
Dan keeps its exact pinned commit and never vendors or copies the library.
Launch with the pinned library on the load path (the released v0.1.1 gem is
also loadable as an optional dependency):

```sh
RUBYLIB=/path/to/aot_mcp/lib ruby exe/dan-mcp
```

The server is `dan-mcp` (`server_info = {"name":"dan-mcp","version":
<Dan::VERSION>}`) and advertises only the three implemented tools below.
`dan-mcp` performs no selection logic of its own: each tool reuses the frozen
CLI option grammar/loaders and the same `Dan::Selection::Service` pipeline.

## Protocol surface

- MCP revision `2025-11-25`, stdio transport, bounded LF JSON-RPC framing.
- `initialize`, `notifications/initialized`, `ping`, `tools/list`, `tools/call`
  and the standard JSON-RPC/envelope errors are provided by the pinned
  `AotMCP::Server`. Capabilities are exactly `{"tools":{}}`.
- stdout carries only complete MCP JSON-RPC messages followed by one LF. Dan
  writes no diagnostics to stdout and configures the stdout stream as UTF-8
  before serving (the same explicit defense as the CLI, verified under
  `-EUS-ASCII`/`LANG=C` with non-ASCII snapshot/config data).
- Notifications and inbound response-shaped frames are silent. Clean EOF exits
  0 and fatal read/write failure exits 1 (`AotMCP::Server#serve_stdio`).
- Schema-invalid tool arguments and tool execution/validation failures are
  in-band `isError: true` results (aot_mcp M1-H policy D-7/D-11). Unknown tool
  names are JSON-RPC `-32602`, unknown methods `-32601`, duplicate initialize
  `-32600`, malformed JSON `-32700`, and unreadable/oversized frames follow the
  pinned aot_mcp transport rules.
- The adapter uses only aot_mcp's bounded JSON Schema subset in `inputSchema`
  (no `$ref`, `pattern`, `oneOf`/`anyOf`). `outputSchema` is intentionally not
  declared: Dan's `dan.selection-record/v1` schema uses keywords outside that
  subset, and the record is validated by Dan's own frozen schema before return.
  Successful results carry the Dan document in `structuredContent` and its
  canonical JSON bytes in `content[0].text` (`{"type":"text","text":"..."}`).

## Tools

Tool names follow the verified aot_mcp allowed alphabet
(`[A-Za-z0-9_.-]`, 1–128 characters).

### `dan.select`

Runs one deterministic, read-only selection over a retained `dan.snapshot/v1`
and `dan.config/v1`.

| Argument | Type | Required | Meaning |
| --- | --- | --- | --- |
| `snapshot_path` | string | yes | retained `dan.snapshot/v1` JSON file (bounded existing `SnapshotFile` read) |
| `config_path` | string | yes | `dan.config/v1` `.json`, `.yaml` or `.yml` file |
| `profile` | string | no | named selection profile |
| `repositories` | string[] | no | 1–64 unique `OWNER/NAME` designators (an explicit null, an explicit empty array, a non-array value or a non-string element is rejected fail-closed); resolved scope must equal snapshot scope |
| `repo_map_path` | string | no | explicit JSON repository map |
| `max_candidates` | integer | no | 1–32, default 32 |
| `filter` | object | no | whole-field Filter override, validated by `dan.config/v1#/$defs/condition` |
| `priority` | object | no | whole-field Priority override, validated by `dan.config/v1#/$defs/priority` |
| `snapshot_ref` | string | no | retained snapshot reference id; default derived as `sha256:<snapshot digest>` |
| `policy_revision` | string | no | opaque policy revision id retained in the record |
| `include_snapshot` | boolean | no | default `false`; `true` retains the raw snapshot payload in the record |

Success result document: the canonical `dan.selection-record/v1` document
(same fields/digest semantics as the CLI/Core). Validation, scope resolution,
override schema checks, exclusions and failures are the frozen CLI/Core ones;
failures return the error document below instead of emitting a partial record.

**Default redaction:** with `include_snapshot` absent or `false`, the record has
`snapshot.payload: null` and a non-null `snapshot.ref` (`snapshot_ref` or the
derived `sha256:<digest>`). The raw private snapshot is never included by
default. Passing `include_snapshot: true` is the only opt-in that retains the
payload; the record digest excludes payload bytes, and the derived ref is used
in both modes when `snapshot_ref` is omitted so the digest is stable across
retention choice. (A CLI record with `--snapshot-ref` unset has `ref: null` and
retains the payload; pass the same explicit `snapshot_ref` on both surfaces to
match digests exactly.) Credentials and environment variables are never read or
echoed by the MCP adapter. Because a ref-only record has no inline snapshot,
`dan.explain` record mode on the default output fails closed with
`retained_snapshot_missing`; use snapshot mode or a record produced with
`include_snapshot: true` (or the CLI).

### `dan.explain`

Explains one issue's selection evidence. `issue` is required and must match the
frozen `OWNER/NAME#N` address grammar. Two modes mirror the CLI:

- **Snapshot mode:** `snapshot_path` + `config_path` are required; selection
  options `profile`, `repositories`, `repo_map_path`, `max_candidates`, `filter`
  and `priority` are accepted. The response is the frozen
  `dan.cli-explain/v1` document (`mode: "snapshot"`). Snapshot mode uses the
  same default derived `snapshot_ref` and payload omission as `dan.select`, so
  its `selection_digest` equals the corresponding `dan.select` record digest.
- **Record mode:** `record_path` is required and selects the retained
  `dan.selection-record/v1` with an inline snapshot payload (as produced by the
  CLI `select` or `dan.select` with `include_snapshot: true`). Response mode is
  `"record"` and no selection or external rule rerun occurs. `repo_map_path` is
  allowed in record mode. Mixing `record_path` with snapshot/config/selection
  options is a fail-closed `conflicting_options` error. A ref-only record fails
  with `retained_snapshot_missing` (exit code 67).

### `dan.validate_config`

Validates one `dan.config/v1` file with the frozen strict loader.

| Argument | Type | Required | Meaning |
| --- | --- | --- | --- |
| `config_path` | string | yes | `.json`, `.yaml` or `.yml` `dan.config/v1` file |

Success document (same as CLI `validate-config`, without echoing configuration
contents):

```json
{
  "schema": "dan.cli-validate-config/v1",
  "valid": true,
  "path": "docs/dan.config.example.yaml",
  "message": "docs/dan.config.example.yaml: valid dan.config/v1"
}
```

Invalid configuration returns the error document with `code: "invalid_config"`,
`exit_code: 65` and the bounded schema/loader violations; it never echoes the
configuration body or credentials. Error `violations` carry only schema-derived
path segments and stable `code` values: loader/schema `detail` values (which
may contain configuration-supplied text such as a rule type, rule id,
duplicate mapping key or unknown key) are omitted, and any non-schema path
segment truncates the path at that point.

## Error document

Tool-origin failures (invalid config/snapshot/record/path, conflicting options,
unknown profile/address, bounds, internal error) return `isError: true` with
`content[0].text` being the canonical JSON of the error document and the same
object in `structuredContent`:

```json
{
  "schema": "dan.mcp-error/v1",
  "exit_code": 65,
  "error": {
    "code": "invalid_config",
    "message": "... is not a valid dan.config/v1",
    "violations": [
      { "path": ["repository_policy", "readiness"], "code": "...", "detail": null }
    ]
  }
}
```

`code` and `exit_code` reuse the frozen CLI taxonomy (64 usage, 65 config,
66 source, 67 record, 69 rule unknown, 70 internal, 74 IO, 76 protocol, 77 replay
mismatch). `detail` and `violations` are present only when applicable. `detail`
carries only bounded scalar values (integers/booleans); configuration, snapshot
and record content never appears in `message` or `detail`.
Unexpected internal failures are sanitized to `code: "internal_error"`,
`exit_code: 70`, message `"internal error"` with no exception class, message,
backtrace or secret. Schema-invalid `arguments` are rejected by aot_mcp before
the handler runs and return the pinned sanitized in-band text
`Invalid arguments for tool <name>: <path> (<keyword>)`.

## Security and scope boundaries

- Read-only: no tracker mutation, no GitHub/network access, no sidecars or other
  writes. The tools read only the caller-supplied local snapshot/config/record/
  repo-map paths through the existing bounded adapters (config 256 KiB, snapshot
  16 MiB, record 64 MiB, repo map 64 KiB); path authorization is the launching
  client's responsibility, the same trust boundary as the CLI.
- No credentials are read or included; environment variables are never echoed.
  Custom-rule execution still uses the existing `RuleHost` allowlist and
  credential denylist, and restricted files are untouched.
- No LLM fallback, grouping, execution management, custom DSL, HTTP/OAuth
  transport, client mode, resources/prompts/sampling/tasks, or new protocol
  generation. Public API names/args here are Dan's tool contract; aot_mcp's own
  API remains provisional until its M4 freeze.
- Known inherited limit from aot_mcp M2: the server is synchronous
  single-reader/single-writer, so `ping` cannot be answered during a long
  handler and EOF/cancellation is observed only after the handler returns.

## Fixtures, examples and verification

- Authored public request sequence: [test/fixtures/mcp/session.jsonl](../test/fixtures/mcp/session.jsonl).
- Tool-declaration/redaction/error contract tests:
  [test/test_mcp_adapter.rb](../test/test_mcp_adapter.rb).
- Real stdio lifecycle/list/call/error tests against pinned aot_mcp:
  [test/test_mcp_stdio.rb](../test/test_mcp_stdio.rb).
- Recorded gate, CRuby/pinned Spinel/clean-runtime and official SDK interop
  evidence with exact commands, revisions and PASS/NOT RUN status:
  [docs/results/2026-12-23-mcp-consumer.md](results/2026-12-23-mcp-consumer.md).
- CRuby 4.1 re-verification with the public pinned revision (PASS on CRuby
  3.4.13/4.0.10/4.1.0 and the 4.1.0 frozen oracle; optional native MCP
  artifact NOT RUN):
  [docs/results/2026-12-30-ruby-4.1-verification.md](results/2026-12-30-ruby-4.1-verification.md).
- Rename migration verification against the pinned `aot_mcp` commit (PASS on
  CRuby 3.4.13/4.0.10/4.1.0 and the 4.1.0 frozen oracle; native MCP NOT RUN):
  [docs/results/2026-12-31-aot-mcp-migration.md](results/2026-12-31-aot-mcp-migration.md).

Run the integration leg locally with the pinned library:

```sh
AOT_MCP_LIB=/path/to/aot_mcp/lib ruby -Ilib -Itest test/test_mcp_stdio.rb
```

If `AOT_MCP_LIB` is absent or empty the integration tests skip explicitly
(NOT RUN in that environment); if it is set but does not contain `aot_mcp.rb`
the suite fails explicitly instead of skipping. The pure adapter/contract tests
still run without aot_mcp. This optional adapter is not a v0.1 release blocker,
and unrun platform/runtime legs are recorded as NOT RUN, never PASS.
