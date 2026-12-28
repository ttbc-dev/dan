# GitHub Source Adapter v1

Status: **Frozen for v0.1 by the issue #14 PR** (technical-spec sections 4
and 8; decisions D-05/D-06/D-07). This document fixes the read-only GitHub
observation adapter that turns the endpoint surface frozen in
[github-observation-v1.md](github-observation-v1.md) into one
`dan.snapshot/v1` `Domain::Snapshot`. The pure field mapping lives in
`Dan::Adapters::GitHub::Mapping` (issue #13); this adapter adds the HTTP
transport, credential handling, pagination loops, bounded retries, request
budget, secondary target reads and snapshot assembly.

## Public surface

`Dan::Adapters::GitHub::Source.new(token:, repositories:, dependency_policy:,
transport: nil, clock: nil, sleeper: nil, max_requests: 10_000,
max_retries: 2, deadline_epoch: nil)`

- `token` — an explicit non-empty credential String (no whitespace or
  control characters, at most 4096 bytes). The adapter never reads the
  environment or the filesystem; the caller supplies the credential.
- `repositories` — an Array of 1–64 unique authorized `owner/name` Strings.
  Duplicate names (case-insensitive) and malformed names raise
  `ArgumentError` before any IO.
- `dependency_policy` — the validated `Dan::Policy::DependencyPolicy`
  (extraction strategies + completion reasons). A wrong type raises
  `ArgumentError`.
- `transport` — an injectable read-only transport with
  `get(url:, headers:)` and `post_json(url:, headers:, body:)` returning a
  `Mapping::Result` whose value is a `Http::Response`. Defaults to
  `Dan::Adapters::GitHub::Http`.
- `clock` — injectable wall clock (`#now` returning a `Time`); supplies
  `observed_at` and the deadline comparison. Defaults to `SystemClock`.
- `sleeper` — injectable retry sleeper (`#wait(seconds)`). Defaults to
  `SystemSleeper`.
- `max_requests` — hard bound on HTTP requests for one observation
  (1..100_000), counting retries and secondary reads.
- `max_retries` — per-request retry bound (0..5) for retryable failures.
- `deadline_epoch` — optional absolute Unix-epoch second deadline; a wait
  or request that cannot fit fails `deadline_exceeded`.

`Source#observe` → `Mapping::Result`:

- success: `value` is a validated `Dan::Domain::Snapshot` (`dan.snapshot/v1`);
- failure: `failure_code` is one of `authentication_failed`,
  `source_unavailable` or `invalid_request`, with a fixed bounded,
  credential-free `detail` string.

Every `observe` call creates fresh per-call state (request budget, scope
maps, observed issues, enrichment flags), so one adapter instance can be
reused or called concurrently without sharing state.

## Observation sequence

1. **Scope resolution** — `GET /repos/{owner}/{name}` for every authorized
   repository. `node_id` is the opaque repository id; `full_name` must
   match the requested name (case-insensitively). A missing/invalid
   `node_id`, mismatched `full_name` or duplicate `node_id` fails closed.
2. **Issue listing** — `GET /repos/{owner}/{name}/issues?state=all&per_page=100`,
   following the `Link` header's `rel="next"` URL verbatim until a page has
   no next link. PR payloads in the shared number namespace (a
   `pull_request` key or a `PR_…` node id) are skipped; everything else
   maps through `Mapping.issue_facts` with `in_flight` left unobserved
   until step 3. Duplicate scoped identity or duplicate display number in
   one repository fails closed. The snapshot bound of 4096 issues is
   enforced.
3. **Per-issue enrichment** — for each observed issue:
   - closing-linked PRs (`closedByPullRequestsReferences`) and
     cross-referenced timeline events (`timelineItems(itemTypes:
     [CROSS_REFERENCED_EVENT])`) through fixed read-only GraphQL queries,
     following `pageInfo.hasNextPage`/`endCursor` until the final page;
   - when the dependency policy configures `github_native`, both
     `dependencies/blocked_by` (paginated REST) and
     `dependencies/blocking` (paginated REST). Blocking items become
     reverse edges (`blocking_item -> target`). The `repository_url`
     designator is matched against the authorized scope case-insensitively
     (GitHub repository names are case-insensitive), and so is the
     `blocked_by` item `repository_url` before the frozen `Mapping.native_refs`
     lookup. Items naming a
     repository outside the authorized scope are omitted: a snapshot edge
     requires an observed in-scope source, so the foreign repository is
     never fetched or assigned an opaque identity. An in-scope blocking
     source that is not yet observed is fetched as a secondary read in
     step 4 so the reverse edge can resolve.
4. **Extraction and secondary reads** — `Dan::Dependency::Extract.run` over
   the observed issues. Dependency references (native or Markdown) naming
   an issue that is inside the authorized scope but not yet observed are
   fetched via `GET /repos/{owner}/{name}/issues/{number}` and enriched in
   the next loop iteration, repeating until a fixpoint. Targets outside the
   authorized scope are never fetched and stay unresolved edges with the
   raw token. A secondary read returning a PR payload fails closed as
   `invalid_request`/`not_an_issue`; a 404/410 fails
   `source_unavailable`.
5. **Snapshot assembly** — issues, edges, scope and coverage are emitted
   in canonical order (scope by canonical owner/name in case-insensitive
   name order with the opaque id as tiebreak, issues by
   `(host, opaque repository, issue)` UTF-8 bytes, edges by the frozen
   extraction order over opaque identities) and validated through
   `Domain::Loader.snapshot`.

## Coverage

- `coverage.issues` is `complete` after a successful listing and enrichment.
- `coverage.in_flight` is `complete` only when both association surfaces
  were read through their final page for every issue.
- `coverage.dependencies` is `complete` when extraction reports no
  unresolved evidence; a non-empty `unresolved` list (for example an
  `absent: unknown` Markdown section) records `incomplete`, which makes
  `complete: false` per the schema.
- A required read that fails never produces a partial snapshot: the whole
  observation fails with the failure code below.

## Failure taxonomy and details

| Condition | failure_code | detail |
| --- | --- | --- |
| 401 | `authentication_failed` | `authentication_failed` |
| 403 (not a rate limit) | `source_unavailable` | `forbidden` |
| 403/429 rate limit with retries exhausted, wait above the 60s cap, or no retry signal | `source_unavailable` | `rate_limited` |
| 404 / 410 | `source_unavailable` | `not_found` / `gone` |
| 301/302/303/307/308 (never followed) | `source_unavailable` | `redirect_not_followed` |
| 5xx (after retries) | `source_unavailable` | `server_error` |
| unexpected HTTP status | `source_unavailable` | `unexpected_status` |
| transport/TLS/timeout/oversized body | `source_unavailable` | `transport_error` / `tls_error` / `response_too_large` |
| 422 | `invalid_request` | `validation_error` |
| malformed JSON, Link header, pageInfo, repository/issue payload, missing identity, changed issue | `source_unavailable` | `malformed_json` / `malformed_link` / `untrusted_next_link` / `malformed_page_info` / `repository_identity_invalid` / `duplicate_repository_identity` / `issue_identity_mismatch` / `issue_changed` / `issue_unavailable` / `duplicate_issue` / `malformed_repository_payload` / `malformed_issue_list` / `malformed_issue` / `malformed_list` / `malformed_association_payload` / `malformed_dependency` / `payload_not_array` / `association_coverage_incomplete` / `repository_outside_scope` |
| caller-contract violations in native ref mapping (malformed source/scope/target) or a PR payload on an issue read | `invalid_request` | `not_an_issue` / `malformed_source` / `malformed_scope` / `malformed_target` |
| GraphQL errors body or NOT_FOUND | `source_unavailable` | `graphql_error` |
| budget exhausted | `source_unavailable` | `budget_exhausted` |
| deadline reached (before a request or a wait that cannot fit) | `source_unavailable` | `deadline_exceeded` |
| issue / dependency bound exceeded | `source_unavailable` | `issue_limit_exceeded` / `dependency_limit_exceeded` |
| extraction or snapshot validation failure, bad clock | `invalid_request` / `source_unavailable` | `extraction_failed` / `snapshot_invalid` / `clock_invalid` |
| untrusted URL constructed internally | `source_unavailable` | `untrusted_url` / `invalid_url` |
| invalid headers or body passed to the transport | `invalid_request` | `invalid_headers` / `invalid_body` / `invalid_method` |

`Mapping::Result` details never include the credential, request headers or
response bodies.

## Retries, waits and budget

- Retryable failures: `429`, `403` with a rate-limit signal (`Retry-After`,
  or `X-RateLimit-Remaining: 0` with `X-RateLimit-Reset`), any `5xx` status
  and transport errors.
- A wait is `Retry-After` seconds, the `X-RateLimit-Reset` delta, or
  exponential backoff `0.5 * 2^attempt`. Backoff applies to transport
  errors, 5xx and a 429 that carries no rate-limit header signal; a 403
  without any rate-limit signal is not retried. Waits above 60 seconds fail
  `rate_limited`/`server_error` without sleeping.
- A wait that does not fit the remaining deadline fails `deadline_exceeded`
  without sleeping.
- Every attempt (including retries and secondary reads) consumes one
  request from `max_requests`; exhausting it fails `budget_exhausted`.

## Transport guarantees (`Dan::Adapters::GitHub::Http`)

- Only `https://api.github.com/...` URLs with port 443, no userinfo, no
  fragment and no whitespace/control characters are accepted; anything else
  fails `invalid_url` before a connection is opened, so the explicit
  credential is never sent elsewhere.
- Header names/values must be non-empty strings without control characters.
- Redirects are never followed; a 3xx is returned as a `Response`.
- Response bodies are bounded at read time (`max_response_bytes`, default
  4 MiB) and the body is rejected whole when the bound is crossed.
- Open/read/write timeouts are finite (10/30/10 seconds by default);
  invalid timeout arguments (nil, non-numeric, non-positive, infinite,
  NaN or non-real Complex values) raise `ArgumentError`; and TLS peer
  verification uses the OS trust store.
- Transport exceptions map to fixed `transport_error` / `tls_error`
  details. `net/http`, `openssl` and `uri` are loaded lazily on first use,
  so `require "dan"` still loads no external feature.

## Identity bridge for extraction

`dan.snapshot/v1` identity is `(host, opaque repository node_id, opaque
issue node_id)`, while the frozen extraction contract (#8) resolves
`owner/repo#N` and issue-URL tokens against a repository designator. The
adapter runs `Dependency::Extract` over designator-keyed shadow identities
(the authorized canonical `owner/name`) and maps every emitted source,
target and unresolved source back to its opaque repository id, re-sorting
the canonical arrays by opaque identity. Native refs are supplied with the
same shadow designators; out-of-scope designators stay `owner/name` and
never resolve. Designator matching is exact (case-sensitive), matching the
frozen extraction grammar; a reference written with different case than the
canonical repository name remains an unresolved edge.

## Security and read-only guarantees

- Only fixed read-only REST GET paths and two fixed read-only GraphQL
  query documents exist in the adapter; no mutation document or write
  endpoint is constructed.
- Issue titles, bodies and association payloads are data only: they are
  mapped to bounded snapshot facts and never interpreted as instructions,
  shell text or secrets. Issue text is never evaluated.
- The credential appears only in the `Authorization` header of requests to
  `api.github.com`; it is never placed in a snapshot, failure detail,
  log or diagnostic.

## Live smoke (read-only)

`experiments/github-api/source_smoke.rb` runs one authenticated read-only
observation of an explicitly named repository with the ambient `gh` token
and prints a sanitized summary (no token, no request headers, no issue
bodies):

```sh
mise exec ruby@4.0.10 -- ruby experiments/github-api/source_smoke.rb ttbc-dev/dan
```

The recorded run and its observed result are in the issue #14 PR body and
`docs/results/2026-12-22-github-source-smoke.md`. Non-empty GitHub-native
issue dependency observation is exercised by
`experiments/github-api/native_dependency_smoke.rb` and recorded in
`docs/results/2026-12-28-native-dependency-live-verification.md` (issue #62).
The live checks are NOT RUN in CI (credentials are unavailable there); fixture
and fake transport tests cover the failure, pagination, partial-read,
secondary-read and redaction paths.

## Deliberate limitations (v0.1)

- ETag/304 conditional reads are not used (verified in #13, not stored).
- Only `github.com` / `api.github.com` is supported; no proxy, pooling or
  GitHub Enterprise host.
- The issue list is not re-read after enrichment; per-issue GraphQL reads
  verify repository id, issue id, number and `updatedAt` against the list
  payload, and a secondary REST read verifies `repository_url` and number.
- Native dependency endpoints are read only when the `github_native`
  strategy is configured; the association surfaces are always read so
  `coverage.in_flight` can be `complete`.
- A non-empty extraction `unresolved` list marks dependency coverage
  `incomplete`, so `Service.run` rejects the snapshot as
  `incomplete_observation`. `dan.snapshot/v1` has no field for extraction
  `unresolved` evidence, so those entries (for example `source_not_observed`
  or `reference_unrepresentable`) are not emitted in the snapshot; only the
  incomplete coverage mark is retained.
