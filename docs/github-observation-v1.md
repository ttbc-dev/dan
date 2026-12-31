# GitHub Observation Contract v1

Status: **Frozen for v0.1 by the issue #13 PR** (technical-spec sections 4
and 8; decisions D-05/D-06/D-07). This document fixes the read-only GitHub
API surface Dan observes, the field-to-fact mapping into `dan.snapshot/v1`,
the repository-boundary rules and the fail-closed behavior when a read
cannot prove its facts.

The HTTP client, credential handling, retry timing and pagination loop
belong to the GitHubSourceAdapter (issue #14). This contract is verified
against the live API and frozen with sanitized fixtures
(`test/fixtures/github/`) plus a pure mapping module
(`Dan::Adapters::GitHub::Mapping`). Verification record:
[docs/results/2026-12-21-github-api-verification.md](results/2026-12-21-github-api-verification.md);
non-empty native issue dependency lists were verified live on 2026-12-28 by
[docs/results/2026-12-28-native-dependency-live-verification.md](results/2026-12-28-native-dependency-live-verification.md).

## Verified environment

| Item | Value |
| --- | --- |
| Verification date | 2026-12-21 |
| API | `https://api.github.com` (`X-Github-Api-Version-Selected: 2022-11-28`) |
| OpenAPI reference | github/rest-api-description commit `d839062202969f0d38fbf465c8bf96ce4dfb4ae7` |
| Auth | ambient `gh` token (`X-Oauth-Scopes: gist, read:org, repo`); read-only probes only |
| Token permissions | repository metadata + issues + pull requests read |
| Probe script | [experiments/github-api/probe.sh](../experiments/github-api/probe.sh) (read-only) |
| Fixture projection | [experiments/github-api/sanitize.py](../experiments/github-api/sanitize.py) |

Every REST probe in the original 2026-12-21 authorized-scope verification was
a GET; GraphQL probes are read-only queries sent as POST /graphql
(`gh api graphql -f query`). No mutation operation was performed and no
tracker mutation occurred in the authorized scope. The separate 2026-12-28
scratch-repository verification (issue #62) used explicit `gh issue create`,
dependency `POST` and state `PATCH` setup mutations only on its dedicated
private scratch repositories outside the authorized scope; Dan's own API
calls remained read-only GET/GraphQL reads.

## Endpoint surface

Executable examples (all verified live unless marked otherwise):

| Read | Request | Verified result | Pagination |
| --- | --- | --- | --- |
| Issue facts | `GET /repos/{owner}/{repo}/issues/{number}` | 200 with full issue payload (`rest-issue.json`); PR numbers return the PR payload with a `pull_request` key | none |
| Repo issues list | `GET /repos/{owner}/{repo}/issues?state=all&per_page=1&page=1` | 200 + `Link: <...&page=2&after=...>; rel="next"` (`pagination.json`) | `per_page` (max 100) + `Link rel="next"` cursor `after=` |
| Native blocked-by | `GET /repos/{owner}/{repo}/issues/{number}/dependencies/blocked_by` | 200 `[]` for every authorized issue (`rest-dependencies.json`); item schema is the OpenAPI `issue` schema | `per_page`/`page` + `Link` |
| Native blocking | `GET /repos/{owner}/{repo}/issues/{number}/dependencies/blocking` | 200 `[]` (`rest-dependencies.json`) | `per_page`/`page` + `Link` |
| Dependency summary | `issue_dependencies_summary` on the issue payload / `issueDependenciesSummary` in GraphQL | `{"blocked_by":0,"total_blocked_by":0,"blocking":0,"total_blocking":0}` for issues; null/absent for PRs | inline |
| GraphQL issue + dependencies | `repository.issue(number:){ blockedBy(first:) blocking(first:) closedByPullRequestsReferences(first:) issueDependenciesSummary }` | connections with `totalCount` + `pageInfo { hasNextPage endCursor }` (`graphql-issue-13.json`, `graphql-associations.json`) | `first` (max 100) + cursor |
| Closing-linked PRs | GraphQL `Issue.closedByPullRequestsReferences` | #8 → PR #33 `MERGED`; #10 → PR #35 `OPEN`; #12 → PR #40 `OPEN`; #13 → none (`graphql-associations.json`, `graphql-issue-8.json`, `graphql-issue-12.json`) | cursor |
| Cross-referenced events | GraphQL `Issue.timelineItems(itemTypes: [CROSS_REFERENCED_EVENT])`; REST `GET /repos/{owner}/{repo}/issues/{number}/timeline` | #10: 6 events (issues #12/#13/#23 + PRs #33 `MERGED`, #35 `OPEN`, #40 `OPEN`); taisan#745: cross-repo issues/PR with `isCrossRepository: true` (`graphql-cross-repo-association.json`) | cursor / `per_page` |
| Pull request facts | `GET /repos/{owner}/{repo}/pulls/{number}` | 200 with `state`, `draft`, `merged`, `merged_at` (`rest-pr-payload.json` carries the same `draft`/`pull_request.merged_at` on the issue payload) | none |
| Error bodies | `GET /repos/{owner}/{repo}/issues/999999` (404), invalid token (401) | `{"message":"Not Found",...}`, `{"message":"Bad credentials",...}` (`rest-errors.json`) | — |

GraphQL issue-number boundary: `repository.issue(number:)` resolves issues
only. For a PR number (`dan#1`, PR #1) GraphQL returns `NOT_FOUND`
(`graphql-pr-number-boundary.json`) while REST `/issues/1` returns the PR
payload. The adapter therefore reads issues through REST and rejects any
payload carrying `pull_request`.

Live verification outside the original authorized scope (issue #62,
dedicated private scratch repositories): the non-empty
`blocked_by`/`blocking` item array was observed live on 2026-12-28 and
matches the pinned OpenAPI `issue` schema; the empty-array response was
verified earlier. Record:
[docs/results/2026-12-28-native-dependency-live-verification.md](results/2026-12-28-native-dependency-live-verification.md).

Unsupported / not observed live in the authorized scope:

- Native dependency list pagination above one item (and more than one
  blocking item) remains fixture-covered; the single non-empty item shape
  was verified live only in the dedicated private scratch repositories
  above, not in the authorized scope.
- 410 Gone, 301 renamed-repository redirects, secondary rate limits
  (403 + `Retry-After`) and 5xx were not reproduced live; they are
  classified fail-closed from the pinned OpenAPI responses and rate-limit
  headers (`pagination.json` records `X-Ratelimit-*`).

## Field-to-fact coverage (`dan.snapshot/v1` `observedIssue`)

| Snapshot fact | GitHub source | Mapping rule | Verified |
| --- | --- | --- | --- |
| `repository` | adapter scope (`GET /repos/{owner}/{repo}` `node_id`, e.g. `R_kgDOWRKngA`) | opaque repository id, never `owner/name` | yes |
| `issue` | issue payload `node_id` (e.g. `I_kwDOWRKngM8AAAABpqQH2w`) | opaque issue id; PR `node_id` (`PR_…`) is rejected as not-an-issue | yes |
| `display_number` | `number` | integer ≥ 1; metadata, never identity | yes |
| `revision` | `updated_at` (REST) / `updatedAt` (GraphQL) | validated date-time string; absent/null → `null` (unbound); present-but-invalid → failure | yes |
| `content_digest` | derived from `title` and `body` | `sha256("s1-issue-v1:" + title + "\n" + body)` (frozen Taisan derivation, issue #17); `null` when either half is unobserved | yes |
| `title` | `title` | boundedText (≤1024 chars, no forbidden controls); absent/null → `null`; out of bounds → failure | yes |
| `body` | `body` | `null` on a 200 response is an **observed empty body** → `""`; absent key → `null` (unobserved); boundedText ≤262144 chars | yes |
| `labels` | `labels[].name` | API order preserved; ≤64 labels, each 1–256 chars, no controls; `null` when unobserved | yes |
| `milestone` | `milestone.title` | id (≤512 bytes, no controls) or `null` (no milestone) | yes |
| `state` | `state` (`open`/`closed`) | verbatim; any other value → failure | yes |
| `state_reason` | `state_reason` (REST) / `stateReason` (GraphQL) | retained verbatim (see completion reasons); absent/null → `null` | yes |
| `created_at` | `created_at` | validated date-time or `null` | yes |
| `updated_at` | `updated_at` | validated date-time or `null` | yes |
| `in_flight` | PR associations (below) | array of `InFlightFact` or `null` when associations were not observed | yes |

A missing (absent) key maps to `null` and surfaces through
`missing_facts` (UNKNOWN downstream). A present value that cannot be
represented faithfully (wrong type, out of snapshot bounds, unknown enum)
fails the read closed with `source_unavailable`; no partial fabricated
fact is emitted.

### Revision semantics

- `revision` is the exact GitHub `updated_at` timestamp of the observed
  issue. It changes on issue mutations and is the only issue-level
  revision value GitHub exposes.
- `node_id` is identity, not a revision. `lastEditedAt` (GraphQL) only
  changes on title/body edits (verified: aot_mcp#15, renamed from ruby-mcp#15, has `lastEditedAt`
  equal to `closed_at` and one second before `updatedAt`; dan#8 has
  `lastEditedAt: null` even though `updatedAt` moved when its PR merged),
  so it is not a source revision.
- Resolution limit: `updated_at` has one-second resolution; two mutations
  within the same second share a revision. The REST response also carries a
  weak `ETag` (`W/"…"`); a conditional `If-None-Match` request returned
  `304` (verified). The ETag is a representation validator, not stored in
  the snapshot.
- An absent or `null` `updated_at` leaves `revision` `null`: the issue is
  unbound and can never be proposed (recorded UNKNOWN). A present but
  invalid value fails the mapping (`malformed_timestamp`) rather than
  degrading to `null`, matching the field table above.

### Completion reasons

GitHub exposes the closure reason as `state_reason` (REST enum
`completed | reopened | not_planned | duplicate`) and `stateReason`
(GraphQL `COMPLETED | NOT_PLANNED | REOPENED | DUPLICATE`). Verified live:
`completed` (cli/cli#15366), `not_planned` (aot_mcp#15),
`duplicate` (cli/cli#15399), `reopened` (an issue reopened during issue #62
verification, observed on an open issue); other open issues carry `null`.

The mapping retains the value verbatim; it never reinterprets it. The
frozen resolution contract (#9) decides the meaning:

| Observation | Meaning |
| --- | --- |
| closed + reason in `completed_state_reasons` (default `["completed"]`) | complete prerequisite |
| closed + `not_planned` or `duplicate` (not configured complete) | blocks dependents (not complete) |
| closed + unknown reason (`reopened` or any other string) | UNKNOWN (`unknown_closure_reason`) |
| closed + `null` reason | UNKNOWN (`unknown_closure_reason`) |
| open | BLOCKED (not complete) |

### Active PR / in-flight associations

Two observed surfaces feed `in_flight`:

1. **Closing-linked PRs** — GraphQL `Issue.closedByPullRequestsReferences`:
   PRs that close (or closed) the issue through a closing keyword.
2. **Cross-referenced PRs** — GraphQL `timelineItems(itemTypes:
   [CROSS_REFERENCED_EVENT])` or REST `/issues/{number}/timeline`:
   every issue or PR that mentions the issue. Only pull-request sources
   become facts (GraphQL `source.__typename == "PullRequest"`; REST
   `source.issue.pull_request` present); cross-referenced issues are not
   work associations.

`Mapping.association_observation(closing:, cross:, closing_coverage:,
 timeline_coverage:)` is the primary entry point: it returns the facts
paired with the coverage mark of the reads that produced them, so a facts
array can never be read as "completely observed" when a surface was not
attempted or failed. `Mapping.in_flight_facts` maps the facts alone.

Fact mapping: `kind = "pull_request"`, `ref =` PR `node_id` (opaque,
stable), `state` (both GraphQL and REST shapes are normalized):

| GitHub observation | `InFlightFact.state` |
| --- | --- |
| `merged == true` / `merged_at != null` / GraphQL `MERGED` | `"merged"` |
| `CLOSED` (not merged) | `"closed"` |
| `OPEN` with `isDraft == true` / REST `draft == true` | `"draft"` |
| `OPEN` not draft | `"open"` |
| anything else / missing | `null` (UNKNOWN downstream) |

- Duplicates collapse by `ref`; a known state beats `null`; two conflicting
  known states become `null` (UNKNOWN).
- Facts are sorted deterministically by `(ref, state)`.
- Cross-repository associations: the in-scope issue's timeline payload
  carries the foreign PR's inline state and repository id (verified:
  taisan#745 cross-referenced by PR #861 in another repository). The
  inline state is mapped; the foreign repository is never fetched. If the
  inline state is missing or unrecognized the fact state is `null`
  (UNKNOWN).
- `in_flight` is `null` (unobserved) when neither surface was read; it is
  never synthesized as `[]` from a failed read.

Coverage: `coverage.in_flight` is `complete` only when both surfaces were
fetched through their final page without error; otherwise `incomplete`
(a read failed or was truncated) or `unknown` (a surface was not
attempted). The frozen availability contract turns an incomplete or
unknown coverage into UNKNOWN, never AVAILABLE.

## Repository boundaries

- **Shared number namespace**: issues and pull requests share one number
  space per repository. REST `/issues/{number}` returns PRs too (they carry
  `pull_request` and a `PR_…` `node_id`); GraphQL `repository.issue` does
  not resolve PR numbers (`NOT_FOUND`). An issue read that returns a PR
  payload is rejected as `invalid_request` / `not_an_issue`.
- **Opaque identity**: `(host, repository node_id, issue node_id)`.
  `owner/name`, display number and URLs are metadata, never identity.
- **Authorized scope**: the adapter observes only the 1–64 authorized
  repositories. Native dependency targets are resolved only through that
  scope: a target in an authorized repository maps to its opaque scope id;
  a target outside the scope keeps its `owner/name` designator so
  extraction retains an unresolved edge with the raw token
  (`<owner>/<repo>#<number>`) — the foreign repository is never fetched or
  resolved.
- **Secondary target reads**: dependency targets outside the selection
  Filter but inside the authorized scope may be fetched; nothing outside
  the authorized scope is fetched opportunistically.

## Pagination and coverage

- REST: `per_page` (max 100) and `page`; the `Link` header's `rel="next"`
  URL is authoritative and may carry a cursor parameter (`after=…`).
  Follow it verbatim; do not construct page numbers. A read is complete
  only when the last page has no `rel="next"`.
- GraphQL: `first` (max 100) with `pageInfo { hasNextPage endCursor }`;
  continue with `after: endCursor` until `hasNextPage` is false.
- Coverage marks: `read_coverage(fetched:, complete:, failed:)` yields
  `complete` only when fetched, not failed, and complete; `incomplete`
  when a page failed or a next page was not followed; `unknown` when the
  read was not attempted.
- Snapshot `coverage.issues` / `coverage.dependencies` / `coverage.in_flight`
  follow the same rule per aspect. `complete: true` is valid only when all
  three aspects are `complete` (enforced by `dan.snapshot/v1`).

## Failure taxonomy (fail-closed)

| HTTP / condition | Failure code | Effect |
| --- | --- | --- |
| 401 (bad credentials) | `authentication_failed` | fails the entire live selection; never an empty backlog |
| 403 / 429 (rate limit, `Retry-After`) | `source_unavailable` | fails the read; retry timing is the adapter's (#14) |
| 404 / 410 (missing, deleted, issues disabled) | `source_unavailable` | fails the read; never inferred as empty facts |
| 301 (renamed repository redirect) | `source_unavailable` | redirects are not followed implicitly |
| 5xx / transport error / timeout | `source_unavailable` | fails the read |
| 422 (validation error) | `invalid_request` | programming error, not a data failure |
| 200 with a PR payload for an issue read | `invalid_request` (`not_an_issue`) | rejected |
| 200 with unrepresentable values (bounds, wrong types) | `source_unavailable` | rejected, no partial facts |

A required read that fails never produces an empty list, `false`, or a
partial success: the aspect coverage becomes `incomplete`/`unknown` or the
whole live selection fails.

## Native and Markdown reconciliation

Native dependency records and Markdown section references feed the same
extraction contract (#8). The mapping turns a `dependencies/blocked_by`
item into an `Extract::NativeRef` (`source` identity, `host`, opaque scope
designator or out-of-scope `owner/name`, `number`, raw
`<owner>/<repo>#<number>`); the Markdown strategy scans the configured
section of the observed body.

The recorded reconciliation fixture (`test/fixtures/github/`,
`test/test_github_mapping.rb#test_native_and_markdown_reconciliation_fixture`)
uses the real payloads of dan#16 (body declares #12, #14, #15 under
`## Dependencies`) plus mapped native refs for #12 and #23:

- #12 is named by both strategies → two edges with distinct origins
  (`github_native` and `markdown_section:Dependencies`) and the same
  resolved target identity;
- #14 and #15 exist only as Markdown references → Markdown edges;
- #23 exists only as a native record → native edge;
- a target outside the authorized scope (cli/cli#15366) becomes an
  unresolved edge retaining `cli/cli#15366` as `target_ref`.

## Fixtures

All fixtures are sanitized recordings under `test/fixtures/github/`
(projection rules in `experiments/github-api/sanitize.py`):

- identity-bearing keys (user/assignee/author/creator/editor/mergedBy/
  avatar/login/…) are dropped recursively from every written document;
- repository owners outside the allowlist (`ttbc-dev`, `cli`) are replaced
  by `external-owner` on every locator surface: `nameWithOwner` fields,
  `https?://api.github.com/repos/<owner>/<repo>` URLs and
  `https?://(www.)?github.com/<owner>/<repo>` URLs (including URLs embedded
  in title/body text); bare `owner/repo` prose without a URL stays as
  recorded;
- credential-shaped URL query parameters retained inside captured text
  (`signature`, `sig`, `sign`, `hmac`, `token`, `api_key`, `key`, `secret`,
  `password`, `credentials`, `X-Amz-Credential`, …) keep only the parameter
  name with a `redacted` value; real GitHub credentials are banned outright
  by `test_fixtures_are_sanitized`;
- the 401 probe uses an invalid non-token string and only the error body is
  retained.

| Fixture | Content |
| --- | --- |
| `rest-issue.json` | REST issue payload (ttbc-dev/dan#13) |
| `rest-issue-12/14/15/16/23.json` | REST issue payloads used by the reconciliation fixture |
| `rest-pr-payload.json` | PR payload returned by REST `/issues/35` (`pull_request` key; `issue_dependencies_summary` projected as `null` — absent on the wire) |
| `rest-pr-merged-1.json` | merged PR payload returned by REST `/issues/1` (`pull_request.merged_at` set) |
| `rest-pull-35.json` | REST `/pulls/35` state fields (`state`, `draft`, `merged`, `merged_at`) |
| `rest-issue-empty-body.json` | cli/cli#15366: `body: null`, closed/completed |
| `rest-issue-not-planned.json` | historical pre-rename capture of ttbc-dev/ruby-mcp#15 (renamed to aot_mcp): closed/not_planned; `repository_url` remains the historical ruby-mcp URL |
| `rest-issue-duplicate.json` | cli/cli#15399: closed/duplicate |
| `rest-dependencies.json` | live empty `blocked_by`/`blocking` arrays for #13 |
| `rest-errors.json` | recorded 401 and 404 bodies with status |
| `native-dependencies.json` | `blocked_by` item shape (pinned OpenAPI issue schema) using recorded issue payloads: in-scope #12/#23 and out-of-scope cli/cli#15366 (relation synthetic; no authorized repo uses native dependencies) |
| `graphql-issue-13.json` | GraphQL issue + empty dependencies + empty closing references |
| `graphql-associations.json` | #10 closing-linked PR #35 + 6 timeline cross-references |
| `graphql-issue-8.json` | #8 closed/completed with merged PR #33 |
| `graphql-issue-12.json` | #12 open with closing-linked PR #40 `OPEN` |
| `graphql-closed-reasons.json` | historical capture with `ruby_mcp` alias key (issue #15 renamed to aot_mcp): COMPLETED / NOT_PLANNED / DUPLICATE examples |
| `graphql-cross-repo-association.json` | taisan#745 cross-repo issue/PR associations |
| `graphql-pr-number-boundary.json` | GraphQL `NOT_FOUND` for PR number 1 |
| `pagination.json` | REST `Link rel="next"` cursor header + GraphQL `pageInfo.hasNextPage` |
| `etag-conditional.json` | weak `ETag` + `If-None-Match` → `304` evidence |
| `rest-timeline-cross-referenced.json` | REST `/issues/10/timeline` cross-referenced events (issues #12/#13/#23, PRs #33 merged / #35 open / #40 open) |

## Deliberate limitations (v0.1)

- Live non-empty native dependency lists are verified for a single item
  (issue #62); native-list pagination above one item and a live closed issue
  with an unknown/null closure reason remain fixture-covered.
- `updated_at` has one-second resolution; ETag/304 is verified but not
  stored.
- PR associations cover closing-linked and cross-referenced PRs only;
  branch-level work, reviews or project-board state are not observed.
- Only `github.com` is mapped by this module; enterprise hosts are not in
  v0.1 scope.
