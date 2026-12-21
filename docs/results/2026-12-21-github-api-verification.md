# Experiment result: M2 — GitHub API verification for observation coverage

Status: **PASS** for the read-only surface that the authorized scope exposes:
issue facts, completion reasons, revisions, native dependency endpoints
(empty), closing-linked and cross-referenced PR associations, pagination
headers and the 401/404 error bodies. Items that the authorized scope cannot
produce live are recorded as NOT RUN and covered from the pinned OpenAPI
description.

Issue: #13 — M2: Verify GitHub dependency and active-work coverage against
real APIs. Contract this freezes: [docs/github-observation-v1.md](../github-observation-v1.md).

## Reproduction

- Date and host: 2026-12-21, macOS arm64 (Darwin 25.6.0), 8 GB RAM.
- Toolchain: `gh version 2.96.0 (2026-07-02)`; CRuby 4.0.10 (development
  pin, `ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM
  [arm64-darwin25]`); Python 3.14.7 (fixture sanitizer only).
- API: `https://api.github.com`, selected API version `2022-11-28`
  (`X-Github-Api-Version-Selected`), auth from the ambient `gh` token
  (`X-Oauth-Scopes: gist, read:org, repo`). No credential is recorded in
  any capture or fixture.
- OpenAPI reference: `github/rest-api-description` commit
  `d839062202969f0d38fbf465c8bf96ce4dfb4ae7`
  (`descriptions/api.github.com/api.github.com.json`), fetched read-only
  on 2026-12-21 to pin response schemas and status codes.
- Probe commands (read-only only: REST GETs plus read-only GraphQL
  queries over POST /graphql; no tracker mutation):

```sh
experiments/github-api/probe.sh --outdir /tmp/github-probe
python3 experiments/github-api/sanitize.py /tmp/github-probe/raw test/fixtures/github
```

The probe writes raw captures under `<outdir>/raw/`; `sanitize.py` projects
them into `test/fixtures/github/` (see the fixture table in the contract
doc). The raw captures are not committed; the sanitized fixtures are.

## Observations

| Check | Live result | Evidence |
| --- | --- | --- |
| REST issue payload | 200; fields `id`, `node_id` (`I_…`), `number`, `title`, `body`, `state`, `state_reason`, `created_at`, `updated_at`, `closed_at`, `labels[].name`, `milestone.title`, `repository_url`, `issue_dependencies_summary` | `rest-issue.json` |
| PR in the issue number namespace | REST `/issues/35` returns the PR payload (`pull_request` key, `PR_…` node id, no `issue_dependencies_summary`); REST `/issues/1` returns merged PR #1 (`pull_request.merged_at` set) | `rest-pr-payload.json`, `rest-pr-merged-1.json` |
| GraphQL issue-number boundary | `repository.issue(number: 1)` returns `NOT_FOUND` ("Could not resolve to an Issue with the number of 1") because #1 is a PR | `graphql-pr-number-boundary.json` |
| Native blocked-by / blocking (REST) | 200 `[]` for every authorized issue (#13 verified; same for all dan issues via `issue_dependencies_summary` counts of 0) | `rest-dependencies.json` |
| Dependency summary | issues carry `issue_dependencies_summary` counts (0); PRs carry `null`/omit it | `rest-issue.json`, `rest-pr-payload.json` |
| GraphQL dependencies | `blockedBy`/`blocking` connections with `totalCount`/`pageInfo`; `issueDependenciesSummary { blockedBy blocking totalBlockedBy totalBlocking }` | `graphql-issue-13.json` |
| Completion reasons | REST `state_reason`: `completed` (cli/cli#15366), `not_planned` (ttbc-dev/ruby-mcp#15), `duplicate` (cli/cli#15399); GraphQL `stateReason`: `COMPLETED`, `NOT_PLANNED`, `DUPLICATE`; open issues `null`; `REOPENED` exists in both enums (OpenAPI + GraphQL introspection) but was not observed on a live issue | `rest-issue-empty-body.json`, `rest-issue-not-planned.json`, `rest-issue-duplicate.json`, `graphql-closed-reasons.json` |
| Revision fields | `updated_at` = `2026-12-18T15:27:17Z` on dan#13; GraphQL `updatedAt` identical; `lastEditedAt` null on unedited issues (dan#8); on ruby-mcp#15 `lastEditedAt` equals `closed_at` and is one second before `updatedAt` | `rest-issue.json`, `graphql-issue-8.json`, `graphql-closed-reasons.json`, `rest-issue-not-planned.json` |
| ETag conditional read | single issue GET returns weak `ETag` (`etag-conditional.json` records `W/"3e49c82a…"`); `If-None-Match` returns `304` | `etag-conditional.json` |
| Closing-linked PRs | #8 → PR #33 `MERGED`; #10 → PR #35 `OPEN`; #12 → PR #40 `OPEN`; #13 → none | `graphql-associations.json`, `graphql-issue-8.json`, `graphql-issue-12.json` |
| Cross-referenced timeline | #10: 6 events — issues #12/#13/#23 and PRs #33 `MERGED`, #35 `OPEN`, #40 `OPEN`; REST `/issues/10/timeline` matches | `graphql-associations.json` |
| Cross-repository association | taisan#745 cross-referenced by issues #857/#860 and PR #861 in an out-of-scope repository (`isCrossRepository: true`, inline state `OPEN`) | `graphql-cross-repo-association.json` |
| Pull request state fields | REST `/pulls/35`: `state: open`, `draft: false`, `merged: false`, `merged_at: null`; GraphQL PR node: `state`, `isDraft`, `merged` | `rest-pull-35.json`, `graphql-associations.json` |
| Pagination | REST `Link: <…&page=2&after=…>; rel="next"`; GraphQL `pageInfo { hasNextPage: true, endCursor }`; `X-Ratelimit-*` headers present | `pagination.json` |
| Error bodies | 401 `{"message":"Bad credentials","status":"401"}` (invalid non-token string); 404 `{"message":"Not Found","status":"404"}` (`gh api -i`, real token never in curl argv) | `rest-errors.json` |
| REST timeline cross-referenced events | #10: 6 events — issues #12/#13/#23 (no `pull_request`) and PRs #33 (`state: closed`, `merged_at` set), #35/#40 (`state: open`, `merged_at: null`) | `rest-timeline-cross-referenced.json` |

## NOT RUN / not observable in the authorized scope

- **Non-empty native dependency list**: no repository in the authorized
  scope (`ttbc-dev/*`) has native issue dependencies; the endpoints
  returned `[]`. The item schema is pinned from the OpenAPI `issue` schema
  and exercised with recorded issue payloads in
  `native-dependencies.json` (relation synthetic).
- **410 Gone / 301 redirect / 403 secondary rate limit / 5xx**: not
  triggered read-only; classified from the pinned OpenAPI responses and
  rate-limit headers.
- **`reopened` state_reason on a live issue**: present in the REST enum
  and GraphQL `IssueStateReason` introspection, not observed on a live
  issue.
- **Scope-boundary abuse**: no attempt was made to read repositories
  outside the authorized scope beyond public GETs already used for the
  recorded fixtures; the boundary rule is enforced by the mapping
  contract and fixtures.

## Notes

- All issue bodies and titles in fixtures are public project text. The
  sanitizer drops user/assignee/creator identities, avatar and profile
  URLs, and replaces the out-of-scope repository owner with
  `external-owner`. `test/test_github_mapping.rb#test_fixtures_are_sanitized`
  enforces this statically.
- The recorded PR #35/#33/#40 payloads include their (public) PR bodies;
  they are kept as recorded because they are the real response shape the
  mapping consumes.
