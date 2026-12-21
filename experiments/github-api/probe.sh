#!/usr/bin/env bash
# experiments/github-api/probe.sh — read-only GitHub API verification for
# issue #13 (docs/github-observation-v1.md).
#
# Runs read-only requests against api.github.com through the ambient `gh`
# credential: REST probes are GETs; GraphQL probes are read-only queries
# sent as POST /graphql (gh api graphql -f query). No tracker mutation. Raw
# captures are written under
# <outdir>/raw/ and then projected into sanitized fixtures by sanitize.py.
#
#   probe.sh --outdir DIR
#
# Exit codes: 0 = all captures complete, 1 = one or more captures failed,
# 64 = usage error, 69 = gh unavailable or unauthenticated. A failed probe
# is recorded as a non-2xx capture, never skipped silently.

set -u

OUTDIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --outdir)
      [ $# -ge 2 ] || { echo "usage: probe.sh --outdir DIR" >&2; exit 64; }
      OUTDIR="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done
[ -n "$OUTDIR" ] || { echo "usage: probe.sh --outdir DIR" >&2; exit 64; }

command -v gh >/dev/null 2>&1 || { echo "gh is not installed" >&2; exit 69; }
gh auth status >/dev/null 2>&1 || { echo "gh is not authenticated" >&2; exit 69; }

RAW="$OUTDIR/raw"
mkdir -p "$RAW"

FAILED=0
get() { # get <name> <path>
  gh api "$2" > "$RAW/$1.json" 2> "$RAW/$1.err" || { echo "FAIL $1" >&2; FAILED=1; }
  [ -s "$RAW/$1.json" ] || { echo "FAIL $1 (empty capture)" >&2; FAILED=1; }
}

# REST issue payloads (issue #13 verification set; public project metadata).
get rest_issue_13 repos/ttbc-dev/dan/issues/13
get rest_issue_16 repos/ttbc-dev/dan/issues/16
get rest_issue_23 repos/ttbc-dev/dan/issues/23
get rest_issue_12 repos/ttbc-dev/dan/issues/12
get rest_issue_14 repos/ttbc-dev/dan/issues/14
get rest_issue_15 repos/ttbc-dev/dan/issues/15
get rest_pr_35 repos/ttbc-dev/dan/issues/35
get rest_issue_empty_body repos/cli/cli/issues/15366
get rest_issue_duplicate repos/cli/cli/issues/15399
get rest_issue_not_planned repos/ttbc-dev/ruby-mcp/issues/15
get rest_pr_1 repos/ttbc-dev/dan/issues/1

# Pull-request state fields: REST /pulls/{n} carries state, draft, merged
# and merged_at — fields the /issues payload's pull_request object omits.
get rest_pulls_35 repos/ttbc-dev/dan/pulls/35

# Native dependency endpoints (empty for every authorized issue: recorded).
get rest_deps_13_blocked_by repos/ttbc-dev/dan/issues/13/dependencies/blocked_by
get rest_deps_13_blocking repos/ttbc-dev/dan/issues/13/dependencies/blocking

# Read-only error bodies: 401 (invalid non-token string, no real
# credential) and 404. The 404 uses gh api so the real token stays out of
# the curl argv; gh api -i keeps the status line for the sanitizer.
curl -s -o "$RAW/rest_error_401.json" -w '%{http_code}' \
  -H "Authorization: token invalid-token-probe" \
  https://api.github.com/repos/ttbc-dev/dan/issues/13 > "$RAW/rest_error_401.status"
[ "$(cat "$RAW/rest_error_401.status")" = "401" ] \
  || { echo "FAIL rest_error_401 (status $(cat "$RAW/rest_error_401.status"))" >&2; FAILED=1; }

gh api -i repos/ttbc-dev/dan/issues/999999 > "$RAW/rest_error_404.raw" 2> "$RAW/rest_error_404.err" || true
head -1 "$RAW/rest_error_404.raw" | grep -q "404" \
  || { echo "FAIL rest_error_404 (not a 404 response)" >&2; FAILED=1; }

# ETag conditional read: the weak ETag from the first response drives an
# If-None-Match re-request, which GitHub answers with 304 (headers only).
gh api -i repos/ttbc-dev/dan/issues/13 2>/dev/null \
  | grep -iE '^(HTTP/|etag:)' | tr -d '\r' > "$RAW/etag_first_headers.txt"
ETAG=$(sed -n 's/^[Ee][Tt][Aa][Gg]:[[:space:]]*//p' "$RAW/etag_first_headers.txt" | head -1)
if [ -n "$ETAG" ]; then
  gh api -i repos/ttbc-dev/dan/issues/13 -H "If-None-Match: $ETAG" \
    > "$RAW/rest_etag_304.raw" 2> "$RAW/rest_etag_304.err" || true
  head -1 "$RAW/rest_etag_304.raw" | grep -q "304" \
    || { echo "FAIL rest_etag_304 (not a 304 response)" >&2; FAILED=1; }
else
  echo "FAIL etag_first_headers (no ETag header on the first read)" >&2
  FAILED=1
fi

# REST timeline cross-referenced events (shape evidence for the REST
# association surface next to the GraphQL timelineItems capture).
get rest_timeline_10 "repos/ttbc-dev/dan/issues/10/timeline?per_page=100"

# Pagination headers: Link rel=next carries a cursor `after=` parameter.
PAGINATION=$(gh api "repos/ttbc-dev/dan/issues?state=all&per_page=1&page=1" -i 2> "$RAW/pagination_rest.err") \
  || { echo "FAIL pagination_rest_headers" >&2; FAILED=1; PAGINATION=""; }
printf '%s\n' "$PAGINATION" | grep -iE '^(HTTP/|link:|x-ratelimit-)' | tr -d '\r' > "$RAW/pagination_rest_headers.txt"
[ -s "$RAW/pagination_rest_headers.txt" ] \
  || { echo "FAIL pagination_rest_headers (empty capture)" >&2; FAILED=1; }

# GraphQL: issue fields, dependencies, closing-linked PRs and timeline
# cross-references (issue #10 has open PR #35 plus merged PR #33 and
# cross-referenced issues; issue #8 has merged PR #33; #13 has none).
graphql() { # graphql <name> <query>
  gh api graphql -f query="$2" > "$RAW/$1.json" 2> "$RAW/$1.err" || { echo "FAIL $1" >&2; FAILED=1; }
  [ -s "$RAW/$1.json" ] || { echo "FAIL $1 (empty capture)" >&2; FAILED=1; }
}

# A capture whose expected outcome is a GraphQL errors body (gh exits
# nonzero on GraphQL errors); a missing errors body is a real failure.
graphql_expect_errors() { # graphql_expect_errors <name> <query>
  gh api graphql -f query="$2" > "$RAW/$1.json" 2> "$RAW/$1.err" || true
  python3 -c 'import json,sys; sys.exit(0 if "errors" in json.load(open(sys.argv[1])) else 1)' \
    "$RAW/$1.json" || { echo "FAIL $1 (no errors body)" >&2; FAILED=1; }
}

graphql graphql_issue_13 '{
  repository(owner:"ttbc-dev", name:"dan") {
    issue(number:13) {
      id number state stateReason updatedAt lastEditedAt
      blockedBy(first:10) { totalCount pageInfo { hasNextPage endCursor } nodes { id number state stateReason repository { id nameWithOwner } } }
      blocking(first:10) { totalCount pageInfo { hasNextPage endCursor } nodes { id number state stateReason repository { id nameWithOwner } } }
      issueDependenciesSummary { blockedBy blocking totalBlockedBy totalBlocking }
      closedByPullRequestsReferences(first:10) { totalCount pageInfo { hasNextPage endCursor } nodes { id number state isDraft merged title repository { id nameWithOwner } } }
    }
  }
}'

graphql graphql_issue_10 '{
  repository(owner:"ttbc-dev", name:"dan") {
    issue(number:10) {
      id number state stateReason updatedAt
      closedByPullRequestsReferences(first:10) { totalCount pageInfo { hasNextPage endCursor } nodes { id number state isDraft merged title repository { id nameWithOwner } } }
      timelineItems(itemTypes: [CROSS_REFERENCED_EVENT], first: 20) {
        totalCount pageInfo { hasNextPage endCursor }
        nodes { ... on CrossReferencedEvent { createdAt isCrossRepository source { __typename ... on PullRequest { id number state isDraft merged title repository { id nameWithOwner } } ... on Issue { id number state title repository { id nameWithOwner } } } } }
      }
    }
  }
}'

graphql graphql_issue_8 '{
  repository(owner:"ttbc-dev", name:"dan") {
    issue(number:8) {
      id number state stateReason updatedAt lastEditedAt
      closedByPullRequestsReferences(first:10) { totalCount pageInfo { hasNextPage endCursor } nodes { id number state isDraft merged title repository { id nameWithOwner } } }
    }
  }
}'

graphql graphql_issue_12 '{
  repository(owner:"ttbc-dev", name:"dan") {
    issue(number:12) {
      id number state stateReason updatedAt
      closedByPullRequestsReferences(first:10) { totalCount pageInfo { hasNextPage endCursor } nodes { id number state isDraft merged title repository { id nameWithOwner } } }
    }
  }
}'

graphql graphql_closed_reasons '{
  taisan: repository(owner:"ttbc-dev", name:"taisan") { issue(number:713) { number state stateReason } }
  ruby_mcp: repository(owner:"ttbc-dev", name:"ruby-mcp") { issue(number:15) { number state stateReason updatedAt lastEditedAt } }
  cli: repository(owner:"cli", name:"cli") { issue(number:15399) { number state stateReason } }
}'

# Cross-repository association: taisan#745 is cross-referenced by issues and
# a PR in an out-of-scope repository (inline state in the timeline payload).
graphql graphql_cross_repo_745 '{
  repository(owner:"ttbc-dev", name:"taisan") {
    issue(number:745) {
      id number state stateReason updatedAt
      timelineItems(itemTypes: [CROSS_REFERENCED_EVENT], first: 20) {
        totalCount pageInfo { hasNextPage endCursor }
        nodes { ... on CrossReferencedEvent { createdAt isCrossRepository source { __typename ... on PullRequest { id number state isDraft merged title repository { id nameWithOwner } } ... on Issue { id number state title repository { id nameWithOwner } } } } }
      }
    }
  }
}'

# Number-namespace boundary: dan#1 is a pull request, so GraphQL
# repository.issue(number:1) resolves to NOT_FOUND (error capture) while
# REST /issues/1 returns the PR payload above.
graphql_expect_errors graphql_pr_number_1 '{
  repository(owner:"ttbc-dev", name:"dan") { issue(number:1) { number state } }
}'

# GraphQL pagination: a connection with more pages reports hasNextPage and
# an endCursor (read-only, one item).
graphql graphql_pagination '{
  repository(owner:"cli", name:"cli") {
    issue(number:15401) { number timelineItems(first:1) { totalCount pageInfo { hasNextPage endCursor } } }
  }
}'

if [ "$FAILED" -ne 0 ]; then
  echo "probe.sh: one or more captures failed (see $RAW/*.err)" >&2
  exit 1
fi
echo "captured raw responses into $RAW"
