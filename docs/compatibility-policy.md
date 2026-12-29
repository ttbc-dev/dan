# Dan 0.x API and schema compatibility policy

Status: **policy for v0.1.x (pre-1.0)**; v0.1.0 shipped CRuby 3.4.x/4.0.x
support and main prepares v0.1.1 CRuby 4.1.x support (issue #72).

Dan follows semantic versioning (`MAJOR.MINOR.PATCH`) while remaining below
`1.0.0`. Because `0.x` releases are pre-1.0, compatibility is guaranteed only
where stated below.

## Versioning rules during 0.x

- **Patch releases (`0.1.x`)** contain compatible bug fixes, security fixes,
  documentation and evidence updates. They do not intentionally break the
  frozen CLI grammar, versioned `dan.*` document schemas, Taisan selector wire
  mapping or documented public Ruby surfaces.
- **Minor releases (`0.x.0`, `0.2.0`, ...)** may contain breaking changes to
  public Ruby APIs, CLI options, configuration semantics, snapshot/record
  formats or protocol mappings. Such changes must be called out in the release
  notes and, for schema changes, must use a new versioned schema identifier.
- **1.0.0 and later** will define the longer-term compatibility guarantee. No
  such guarantee is implied for `0.x`.

The version is defined in `lib/dan/version.rb` and `dan.gemspec`. Toolchain
pins and the native compiler pin are recorded separately in `toolchain.json`
and are not silently changed: the pinned Spinel compiler and Ruby matrix
require explicit cross-runtime regression evidence before a change.

## Versioned document schemas

Dan's wire documents carry explicit schema identifiers. The frozen v0.1
identifiers are:

| Document | Identifier |
| --- | --- |
| Snapshot observation | `dan.snapshot/v1` |
| Configuration and policy | `dan.config/v1` |
| Selection record | `dan.selection-record/v1` |
| Taisan selector policy registry | `dan.selector-policy/v1` |
| Custom-rule protocol | `dan.rule/v1` |
| Toolchain manifest | `dan.toolchain/v1` |
| Taisan selector protocol | protocol version `"1"` |

Within `0.1.x`, these `v1` schemas and their semantic digests are treated as
frozen. Incompatible changes require a new identifier such as
`dan.snapshot/v2`; an existing `v1` document is never silently reinterpreted
under new semantics.

An input document declaring an unsupported or wrong schema identifier fails
closed rather than being coerced or partially accepted. For the CLI this is
exit code `76` (`incompatible_protocol`). Taisan selector requests with the
wrong protocol version or capabilities receive the documented wire failure
responses (`unsupported_version` / `unsupported_capability`) instead of partial
selection.

## API, CLI and extension surfaces

The following surfaces are versioned with Dan:

- **CLI grammar and output:** `dan select`, `dan explain`, `dan replay`,
  `dan validate-config`, `dan version`, `dan help`, canonical JSON output and
  the documented exit-code taxonomy (`docs/cli-v1.md`).
- **Configuration grammar:** `dan.config/v1`, including structural predicates,
  readiness rule identifiers/versions (`builtin/*` v1 and registered custom
  rule `id` + `version`), dependency strategies and selection profiles.
- **Selection records and replay:** `dan.selection-record/v1`, retained
  effective policy and snapshot payload, digest verification and replay
  semantics.
- **Taisan selector:** `dan.selector-policy/v1` registry resolution,
  `policy_revision` exact-match semantics, `selector_version` for selection
  semantics and Selector Protocol v1 wire mapping.
- **Custom rules:** `dan.rule/v1` request/response contract and bounded
  process host behavior.
- **Optional MCP:** tool names `dan.select`, `dan.explain` and
  `dan.validate_config` over the pinned `ruby-mcp` protocol revision.

Additive optional fields are permitted only where the frozen schema explicitly
allows them. Unknown fields, duplicate keys, unknown rule versions, unsupported
protocol versions and incomplete coverage fail closed.

## Schema and dependency pins

- Schema files live under `schemas/` and are shipped with native artifacts
  beside the executables. A native artifact resolves its sibling complete
  schema set first.
- Ruby runtime compatibility: CRuby `3.4.x`, `4.0.x` and `4.1.x` from v0.1.1
  on (v0.1.0 supported 3.4.x/4.0.x), with exact verified patch pins in
  `toolchain.json` and CI. The minimum supported series remains 3.4; the gem
  requirement is `>= 3.4, < 4.2`. CRuby 4.1.0 is the development pin and the
  frozen-string-literal semantic oracle on main.
- Native targets verified for v0.1: `macos-arm64` and `linux-x86_64` only.
- Optional MCP pins `ruby-mcp` at commit
  `aa67105321418a8180ac6aa0b7017a6b92cb3c18`; no released gem is assumed.
  That public revision is verified on CRuby 3.4.13/4.0.10/4.1.0 and the 4.1.0
  frozen-string oracle; the native MCP artifact remains NOT RUN.
- Taisan selector pins Selector Protocol v1; the protocol pin and its hashes
  are recorded in `docs/pins/taisan-selector-protocol.json`.

## Advisory upstream compatibility tracking

Scheduled/manual verification against Spinel upstream master and latest
non-draft/non-prerelease releases is advisory maintenance evidence only (see
[upstream-compatibility.md](upstream-compatibility.md)). It does not change
this compatibility policy, the committed compiler pin, the supported CRuby
matrix or any release gate; a new upstream revision is a promotion candidate
requiring reviewed evidence on both native targets and full distribution
regression checks. No continuous compatibility guarantee is claimed during
unverified gaps, and upstream source/artifacts are never promoted directly to
a release.

## Deprecation and removal

During `0.x`, a deprecated surface may be removed in a later minor release
with a release-note entry; no multi-minor deprecation window is promised before
`1.0.0`. Patch releases do not remove documented v0.1 surfaces.

## Limitations of this policy

This policy does not claim compatibility for:

- targets or runtimes marked NOT RUN (Windows, Linux arm64, macOS x86-64 and
  other native targets; optional MCP native artifact),
- live integrations whose evidence is explicitly marked upstream-unverifiable
  or NOT RUN (Linux x86-64 native Taisan launcher/admission E2E, the CI
  Taisan integration leg without `TAISAN_BIN`, live GitHub failure statuses,
  and dependency-list pagination above one item),
- private/internal Ruby classes or files not documented as public contracts.
