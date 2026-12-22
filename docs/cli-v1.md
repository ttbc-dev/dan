# Dan CLI Contract v1

Status: **Frozen for v0.1 by the issue #16 PR** (technical-spec section 10,
D-08/D-09; product-spec sections 3, 11). This document fixes the argv
grammar, output/stream contract and exit-code taxonomy for `dan select`,
`dan explain`, `dan replay` and `dan validate-config`. Every command routes
through the same Core (`Policy::Loader`, `Policy::Resolver`,
`Selection::Service`, `Domain::Loader`) and never reimplements selection
semantics in the CLI.

## Source adapter seam

The live GitHub observation adapter is issue #14 (still open). This PR
introduces the explicit source adapter `Dan::Adapters::SnapshotFile`, which
reads a retained `dan.snapshot/v1` JSON file with a bounded read, strict
duplicate-key JSON parsing and the same `Domain::Loader.snapshot` contract a
live snapshot passes. `select` and `explain` therefore take `--snapshot PATH`.
A live `GitHubSourceAdapter` will implement the same source seam without
changing the Core or the CLI output/exit contract; until then no command
performs network access or reads credentials.

## Commands

```text
dan select --snapshot PATH --config PATH [options]
dan explain --issue OWNER/NAME#N (--snapshot PATH --config PATH | --record PATH) [options]
dan replay --record PATH
dan validate-config (--config PATH | PATH)
dan version
dan help
```

Options accept `--name value` and `--name=value`. Unknown, duplicate
(non-repeatable), missing-value and unexpected positional arguments are usage
errors. `--format json` is accepted by every machine command and is the only
supported encoding; any other value is a usage error. Output is canonical
UTF-8 JSON (`Schema::CanonicalJson`) followed by a single newline.

### `dan select`

| Option | Meaning |
| --- | --- |
| `--snapshot PATH` | required; retained `dan.snapshot/v1` JSON observation |
| `--config PATH` | required; `dan.config/v1` JSON/YAML document (`.json`, `.yaml`, `.yml`) |
| `--profile NAME` | optional named profile from `selection_profiles` |
| `--repo OWNER/NAME` | repeatable; when present the snapshot scope must equal the requested unique set (1–64) |
| `--max-candidates N` | integer 1–32; default 32 |
| `--filter JSON` | whole-field Filter override (inline JSON condition object) |
| `--priority JSON` | whole-field Priority override (inline JSON priority object) |
| `--sidecar PATH` | optional path receiving the exact stdout record bytes |
| `--snapshot-ref REF` | optional retained snapshot reference id recorded in the record |
| `--policy-revision ID` | optional opaque policy revision id recorded in the record |

Stdout is the `dan.selection-record/v1` record. A valid selection with zero
candidates (complete coverage, zero observed issues, or all issues filtered)
is still exit 0 with a normal record.

Whole-field overrides follow `Policy::Resolver`: `--filter` replaces the
profile's Filter entirely and records origin `invocation`; `--priority`
replaces the profile's Priority entirely and records origin `invocation`. An
explicit empty Filter condition (`{"all":[]}`) widens to repository-policy
scope without bypassing standing exclusions. Absence of an override inherits
the profile or default.

`--sidecar PATH` is written atomically: the exact stdout bytes are written to
a unique temporary file in the same directory (`PATH.tmp.<pid>`) and renamed
over `PATH`. The sidecar path may not equal `--snapshot` or `--config`
(usage error `sidecar_conflict`). A sidecar write failure exits 74 with a
diagnostic and **no** stdout record; any temporary file is removed.

### `dan explain`

`--issue OWNER/NAME#N` is required. Two input modes exist:

- Snapshot mode: `--snapshot PATH --config PATH` plus the same
  `--profile`, `--repo`, `--max-candidates`, `--filter`, `--priority` options
  as `select`. The Core runs the selection and the addressed issue's
  evaluation is emitted.
- Record mode: `--record PATH` reads a retained `dan.selection-record/v1`
  record (must carry its inline snapshot payload) and explains the issue from
  the retained evidence without recomputation or external-rule rerun.
  Mixing `--record` with snapshot/config/selection options is a usage error.

Address resolution uses the snapshot's stored scoped identities and captured
`display_number` (never title or number-as-identity): a malformed address is a
usage error (64), zero matches is `unresolvable_issue_address` (66), and more
than one match (duplicate display numbers or the same repository name across
hosts) is `ambiguous_issue_address` (66).

Stdout document (`dan.cli-explain/v1`):

```json
{
  "schema": "dan.cli-explain/v1",
  "mode": "snapshot",
  "selection_digest": "<record digest>",
  "snapshot": { "digest": "<snapshot digest>", "ref": null },
  "policy": {
    "profile": "milestone",
    "digest": "<effective policy digest>",
    "origins": { "filter": "profile", "priority": "profile" }
  },
  "issue": { "repository": { "host": "github.com", "repository": "acme/widgets" }, "issue": "I_crit", "display_number": 101 },
  "selected": true,
  "rank": 1,
  "evaluation": { "...": "same wire shape as record evaluations[]" }
}
```

### `dan replay`

`--record PATH` is required and reads a retained `dan.selection-record/v1`
JSON document (for example the `select` stdout or its sidecar). Replay calls
`Selection::Service.replay` only: it applies the retained snapshot payload and
effective policy without any refresh, network access or external-rule process
rerun (retained external-rule results are reused by `request_id`; missing or
unverifiable retained observations become UNKNOWN and fail closed). The
recomputed semantic digest must equal the retained digest, otherwise the
command exits 77 (`replay_mismatch`) with expected/actual digests in the
diagnostic detail. On success stdout is the recomputed record JSON.

CLI replay passes no custom-rule invocation facts (`facts_by_issue` is empty),
matching the frozen Core replay contract: a record whose retained external
results require invocation facts fails closed with `replay_mismatch`.

The technical-spec draft named `replay --snapshot PATH --policy PATH`; the
frozen record replay contract from issue #12 requires the retained
`SelectionRecord` (which embeds both the snapshot payload and the effective
policy and binds them by digest), so the record path is the frozen grammar.

### `dan validate-config`

Accepts `--config PATH` or a single positional `PATH` (not both). Extension
must be `.json`, `.yaml` or `.yml`. Reads are bounded by
`Policy::DataSource::MAX_SOURCE_BYTES`; JSON/YAML parsing is the strict
duplicate-key-rejecting parser.

Success stdout:

```json
{ "schema": "dan.cli-validate-config/v1", "valid": true, "path": "...", "message": "<path>: valid dan.config/v1" }
```

## Streams and diagnostics

On success machine stdout is exactly one canonical JSON document and nothing
else. On failure stdout is empty and stderr carries exactly one canonical
JSON document:

```json
{
  "schema": "dan.cli-diagnostic/v1",
  "command": "select",
  "exit_code": 65,
  "error": {
    "code": "invalid_config",
    "message": "...",
    "detail": null,
    "violations": [
      { "path": ["repository_policy", "readiness"], "code": "...", "detail": null }
    ]
  }
}
```

`detail` and `violations` are present only when applicable. `version` and
`help` remain plain-text human commands.

## Exit-code taxonomy

| Code | Name | Meaning |
| --- | --- | --- |
| 0 | ok | success, including a valid-empty selection (zero candidates) |
| 64 | usage | malformed argv/options, missing/unknown options, unexpected positional, unreadable config file, unsupported config extension, malformed `OWNER/NAME#N`, duplicate/over-limit/malformed `--repo`, invalid `--max-candidates`, unsupported `--format`, sidecar/input path conflict |
| 65 | config | invalid `dan.config/v1` document, unknown profile, invalid `--filter`/`--priority` override, invalid effective policy/selection input, invalid custom-rule registration |
| 66 | source | snapshot source unavailable/unreadable, snapshot over the byte bound, invalid `dan.snapshot/v1` document, incomplete observation coverage (`incomplete_observation`), `missing_sort_fact`, scope mismatch, ambiguous/unresolvable issue address |
| 67 | record | unreadable/over-bound/malformed retained record, invalid `dan.selection-record/v1` document, missing retained snapshot payload for explain-from-record, replay input that cannot be decoded |
| 69 | rule unknown | top-level selection failure from an UNKNOWN mandatory priority predicate (`mandatory_predicate_unknown`); UNKNOWN readiness/scope/dependency/availability outcomes are recorded unselected in a success record, never promoted |
| 70 | internal | unexpected internal failure (no backtrace on stdout) |
| 74 | io | sidecar write failure (`sidecar_write_failed`); no stdout record is emitted |
| 76 | protocol | input document declares a schema id/version other than `dan.snapshot/v1`, `dan.config/v1` or `dan.selection-record/v1` (`incompatible_protocol`) |
| 77 | replay mismatch | replay recomputed a different semantic digest (`replay_mismatch`) |

Protocol classification runs before ordinary schema validation so a
`dan.snapshot/v2`, `dan.config/v2` or `dan.selection-record/v2` document is
reported as incompatible protocol (76), distinct from a structurally invalid
document of the supported version.

## Bounds

- config reads: `Policy::DataSource::MAX_SOURCE_BYTES` (262,144 bytes)
- snapshot reads: `Dan::Adapters::SnapshotFile::MAX_SNAPSHOT_BYTES` (16 MiB)
- record reads: `Dan::CLI::MAX_RECORD_BYTES` (64 MiB)
- strict JSON parser: duplicate object keys rejected; depth and node bounds
  enforced (snapshot 2,000,000 nodes, record 4,000,000 nodes)

Over-bound reads fail closed with a classified diagnostic; nothing is
truncated.
