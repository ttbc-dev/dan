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
errors for **every** command; `version` and `help` take no arguments at all,
so any additional option or positional after them is a usage error (64). Every
argv string must be valid UTF-8; an invalid byte sequence is a usage error
(`invalid_encoding`, 64) reported as a strict UTF-8 JSON diagnostic naming the
invoked command when the command token itself is usable (`"dan"` only when
it is not) — never an internal error or an unserializable diagnostic.
`--format json` is accepted by every machine command and is the only supported
encoding; any other value is a usage error. Output is canonical UTF-8 JSON
(`Schema::CanonicalJson`) followed by a single newline.

### `dan select`

| Option | Meaning |
| --- | --- |
| `--snapshot PATH` | required; retained `dan.snapshot/v1` JSON observation |
| `--config PATH` | required; `dan.config/v1` JSON/YAML document (`.json`, `.yaml`, `.yml`) |
| `--profile NAME` | optional named profile from `selection_profiles` |
| `--repo OWNER/NAME` | repeatable; designators resolve through the source adapter (see Repository resolution); when present the resolved scope must equal the snapshot scope (1–64 unique) |
| `--repo-map PATH` | optional explicit repository map (JSON object `OWNER/NAME` → `{host, repository}`) binding designators to the snapshot's scoped opaque repository identities |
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
a randomly named private temporary file in the same directory
(`.<basename>.tmp.<pid>.<random>`) created exclusively with no-follow
protection (`O_CREAT|O_EXCL|O_NOFOLLOW`, mode 0600) and renamed over `PATH`.
A pre-existing file or symlink at any temp path is never truncated or
followed. The sidecar path is compared to `--snapshot`, `--config` and
`--repo-map` by canonical file identity (realpath of the file or its parent
directory plus dev/ino identity), so a sidecar that reaches an input through
a symlinked file, symlinked directory or hard link is rejected as a usage
error (`sidecar_conflict`) before any write. A sidecar write failure exits 74 with
a diagnostic and **no** stdout record; the temporary file this process
created is removed.

### `dan explain`

`--issue OWNER/NAME#N` is required. Two input modes exist:

- Snapshot mode: `--snapshot PATH --config PATH` plus the same
  `--profile`, `--repo`, `--repo-map`, `--max-candidates`, `--filter`,
  `--priority` options as `select`. The Core runs the selection and the
  addressed issue's evaluation is emitted.
- Record mode: `--record PATH` reads a retained `dan.selection-record/v1`
  record (must carry its inline snapshot payload) and explains the issue from
  the retained evidence without recomputation or external-rule rerun.
  `--repo-map` is allowed in record mode for address resolution. Mixing
  `--record` with snapshot/config/selection options is a usage error.

Address resolution resolves `OWNER/NAME` through the source adapter (see
Repository resolution) and then matches the resolved scoped identity plus the
captured `display_number` (never title or number-as-identity): a malformed
address is a usage error (64), an unresolvable designator or zero matches is
`unresolvable_issue_address` (66), and more than one match (duplicate display
numbers or an ambiguous designator) is `ambiguous_issue_address` (66).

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

### Repository resolution (`--repo`, `--repo-map`, `OWNER/NAME#N`)

The frozen GitHub observation contract stores **opaque repository ids** in
`dan.snapshot/v1` scope and issue identities (`docs/github-observation-v1.md`),
never `OWNER/NAME`. The CLI therefore resolves `OWNER/NAME` designators
through the source adapter:

- With `--repo-map PATH`, the map is the authoritative resolution table. It
  is a bounded (64 KiB, 64 entries) strict-JSON object binding each
  `OWNER/NAME` designator to a scoped repository identity:

  ```json
  {
    "acme/widgets": { "host": "github.com", "repository": "R_kgDO_abc" }
  }
  ```

  Every value must satisfy `dan.snapshot/v1#/$defs/repository` and the mapped
  identity must belong to the snapshot scope; a designator absent from the
  map or mapped outside the scope fails closed (`unresolvable_repo`, 66).
  Malformed maps fail closed (`invalid_repo_map`, 66); unreadable maps fail
  with `source_unavailable` (66).
- Without `--repo-map`, a designator resolves only when a snapshot scope entry
  stores exactly that designator string (synthetic/local snapshots). A
  snapshot carrying opaque ids fails closed (`unresolvable_repo` /
  `unresolvable_issue_address`, 66) — ids are never guessed.
- A designator matching more than one scope entry (same repository name across
  hosts without a map) fails closed (`ambiguous_repo` /
  `ambiguous_issue_address`, 66).
- For `select`, every `--repo` designator resolves and the resolved
  `(host, repository)` set must equal the snapshot scope exactly; two
  designators resolving to the same identity or a set mismatch is
  `scope_mismatch` (66).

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

`detail` and `violations` are present only when applicable. `command` names
the invoked command in canonical form (`select`, `explain`, `replay`,
`validate-config`, `version`, `help` — `--version`/`-v` and `--help`/`-h`
normalize to `version`/`help`); an unknown but usable command token is
reported verbatim, and the `dan` program label appears only when the command
token is missing or not valid UTF-8. `version` and `help` remain plain-text
human commands on stdout, but their diagnostics follow the JSON contract.

## Exit-code taxonomy

| Code | Name | Meaning |
| --- | --- | --- |
| 0 | ok | success, including a valid-empty selection (zero candidates) |
| 64 | usage | malformed argv/options, invalid UTF-8 argv (`invalid_encoding`), missing/unknown options, unexpected positional, unreadable config file, unsupported config extension, malformed `OWNER/NAME#N`, duplicate/over-limit/malformed `--repo`, invalid `--max-candidates`, unsupported `--format`, sidecar/input path conflict (`sidecar_conflict`, canonical file identity) |
| 65 | config | invalid `dan.config/v1` document, unknown profile, invalid `--filter`/`--priority` override, invalid effective policy/selection input, invalid custom-rule registration |
| 66 | source | snapshot source unavailable/unreadable, snapshot over the byte bound, invalid `dan.snapshot/v1` document, incomplete observation coverage (`incomplete_observation`), `missing_sort_fact`, unresolvable/ambiguous repository designator (`unresolvable_repo`, `ambiguous_repo`), invalid/unreadable/over-bound repository map (`invalid_repo_map`, `source_unavailable`, `input_too_large`), scope mismatch, ambiguous/unresolvable issue address |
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
- repository map reads: `Dan::Adapters::SnapshotFile::MAX_REPO_MAP_BYTES`
  (64 KiB, 64 entries)
- strict JSON parser: duplicate object keys rejected; depth and node bounds
  enforced (snapshot 2,000,000 nodes, record 4,000,000 nodes, repository map
  4,096 nodes)

Over-bound reads fail closed with a classified diagnostic; nothing is
truncated.
