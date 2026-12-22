# Result: M2 — GitHub source adapter read-only live smoke

Status: **PASS** for one authenticated read-only observation of
`ttbc-dev/dan` (22 observed issues, 35 Markdown dependency edges all
resolved, schema-valid snapshot, no credential leakage). Failure, pagination,
partial-read, secondary-read and redaction paths are verified by recorded
fixtures and a fake transport in the test suite; live rate-limit/redirect/TLS
paths remain NOT RUN.

Issue: #14 — M2: Implement read-only GitHub snapshot observation.
Contract: [docs/github-source-adapter-v1.md](../github-source-adapter-v1.md),
built on [docs/github-observation-v1.md](../github-observation-v1.md).

## Reproduction

- Date and host: 2026-12-22, macOS arm64 (Darwin 25.6.0), Apple arm64.
- Toolchain: `ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM
  [arm64-darwin25]`; `gh version 2.96.0 (2026-07-02)` (ambient read-only
  token, never printed or recorded).
- API: `https://api.github.com`, API version header `2022-11-28`.
- Commands (read-only; only REST GETs and the two fixed GraphQL queries are
  issued by the adapter):

```sh
mise exec ruby@4.0.10 -- ruby experiments/github-api/source_smoke.rb ttbc-dev/dan
mise exec ruby@4.0.10 -- ruby experiments/github-api/source_smoke.rb ttbc-dev/dan --native
```

## Observed results

| Check | Result |
| --- | --- |
| Observation status | ok (exit 0) for both Markdown and native strategy runs |
| Authorized scope | `[{host: github.com, repository: R_kgDOWRKngA}]` |
| Issues observed | 22 (PR payloads in the issue list skipped) |
| Coverage | issues/dependencies/in_flight all `complete`, `complete: true` |
| Markdown `Dependencies` strategy | 35 edges, 35 resolved, 0 unresolved |
| Native strategy | 0 edges (authorized repositories have no native dependencies, matching #13) |
| Snapshot schema | valid against `dan.snapshot/v1` |
| Credential redaction | `token_leaked: false`; no token in snapshot or failure detail |
| Semantic digest (Markdown run) | `9720c4377294b68f10ded5f3a4b88e0b8923b8e61b731a238b08bda6e459e3b1` |
| Semantic digest (native run) | `eb0db016a162aa3167755def0265cb5c4ed6509da4c33ce96928c548a2a902b5` |
| Observed at | `2026-12-22T08:24:27Z` (Markdown), `2026-12-22T08:24:50Z` (native) |

The Markdown run observed all 22 issues with `proposal_bound: true` and no
missing required facts; closed issues carry `state_reason: "completed"` and
open issues `null`; in-flight association counts are populated per issue.

## NOT RUN (environment or read-only scope)

- Live 401/403/429/5xx/301/410 responses, oversized bodies and TLS failures
  — covered by recorded fixtures (`test/fixtures/github/source-*.json`) and
  the fake transport in `test/test_github_source.rb` /
  `test/test_github_http.rb`; a live run would require a bad credential or
  provoking rate limits.
- Cross-repository live secondary read (a Markdown or native reference to a
  second authorized repository) — covered by fixtures; the live smoke
  authorized one repository.
- CI execution of the live smoke — credentials are unavailable in CI; the
  suite covers all deterministic paths.
