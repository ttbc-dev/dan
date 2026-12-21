#!/usr/bin/env python3
"""Project raw GitHub API captures into sanitized fixtures for issue #13.

Reads <rawdir>/* (produced by probe.sh) and writes the fixture set under
test/fixtures/github/. Sanitization is a strict projection:

- only the fields the mapping contract consumes (or needs for shape
  evidence) are retained — REST issue/PR payloads are field-projected
  and GraphQL captures keep exactly their queried shape;
- user / assignee / creator identities, avatars, emails and URLs to user
  profiles are dropped — identity-bearing keys are removed recursively
  from every written document;
- any repository owner outside the project allowlist is replaced by
  "external-owner"; the allowlist is derived here and checked statically
  by test/test_github_mapping.rb. Owners are discovered on every
  repository locator surface retained in fixtures: `nameWithOwner`
  fields, `https://api.github.com/repos/<o>/<r>` URLs and
  `https://github.com/<o>/<r>` HTML URLs (including URLs embedded in
  title/body text). Bare `owner/repo` prose mentions without a URL are
  not repository locators and are left as recorded;
- credentials never appear in any capture (the 401 probe uses an invalid
  non-token string and only the error body is retained).

Usage: sanitize.py <rawdir> <fixture-outdir>
"""

import json
import os
import re
import sys

RAW, OUT = sys.argv[1], sys.argv[2]
os.makedirs(OUT, exist_ok=True)

# Repository owners that may appear in fixtures as recorded (the project
# organization and the public example organization used for out-of-scope
# dependency/association fixtures). Any other owner is an external account
# and is replaced by EXTERNAL_OWNER.
ALLOWED_OWNERS = {"ttbc-dev", "cli"}
EXTERNAL_OWNER = "external-owner"

NAME_WITH_OWNER = re.compile(r"([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)")


def load(name):
    with open(os.path.join(RAW, name)) as fh:
        return json.load(fh)


def load_raw(name):
    with open(os.path.join(RAW, name)) as fh:
        return fh.read()


def external_owners_in(doc):
    """Collect repository owners outside ALLOWED_OWNERS in a document."""
    found = set()

    def walk(node):
        if isinstance(node, dict):
            for key, value in node.items():
                if key == "nameWithOwner" and isinstance(value, str) and "/" in value:
                    owner = value.split("/", 1)[0]
                    if owner not in ALLOWED_OWNERS:
                        found.add(owner)
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)
        elif isinstance(node, str):
            # Repository locators anywhere in a string: API repo URLs and
            # github.com/<owner>/<repo> HTML URLs (html_url fields and
            # URLs embedded in title/body text). Other hosts such as
            # docs.github.com are not repository locators.
            for owner in re.findall(
                r"https?://api\.github\.com/repos/([A-Za-z0-9_.-]+)/", node, re.IGNORECASE
            ):
                if owner not in ALLOWED_OWNERS:
                    found.add(owner)
            for owner in re.findall(
                r"https?://(?:www\.)?github\.com/([A-Za-z0-9_.-]+)/[A-Za-z0-9_.-]+",
                node,
                re.IGNORECASE,
            ):
                if owner not in ALLOWED_OWNERS:
                    found.add(owner)

    walk(doc)
    return found


# Credential-shaped URL query parameters retained inside captured text
# (e.g. third-party signed tracking links in issue/PR bodies) keep only
# the parameter name. The optional dashed prefix covers names like
# x-amz-signature or x-amz-credential. Real GitHub credentials are banned
# outright by test_fixtures_are_sanitized rather than redacted.
# The value class also stops at prose/markdown delimiters so a signed URL
# inside text does not swallow a trailing `)`, `]`, `>`, etc.
CREDENTIAL_PARAM = re.compile(
    r"([?&](?:[A-Za-z0-9_-]+[-_])?"
    r"(?:signature|sig|sign|hmac|token|api_?key|key|secret|passwd|password|credentials?|awsaccesskeyid)=)"
    r"[^&\"'\\\s(){}\[\]<>,;|`]+",
    flags=re.IGNORECASE,
)


def scrub_credential_params(node):
    # Redact on raw string values (before serialization) so the value
    # pattern cannot swallow a JSON-escaped closing quote.
    if isinstance(node, str):
        return CREDENTIAL_PARAM.sub(r"\1redacted", node)
    if isinstance(node, list):
        return [scrub_credential_params(v) for v in node]
    if isinstance(node, dict):
        return {k: scrub_credential_params(v) for k, v in node.items()}
    return node


# Identity-bearing keys are dropped wherever they appear, so a GraphQL
# capture written as-queried can never carry a user/assignee/creator
# field into a fixture (the "identities are dropped" claim applies to
# every written document, not only field-projected REST payloads).
# The set covers GraphQL (author/assignees/mergedBy/participants/…)
# and REST (merged_by/requested_reviewers/…) identity field names;
# keep it in sync with the forbidden-key pattern in
# test/test_github_mapping.rb (test_fixtures_are_sanitized).
IDENTITY_KEYS = {
    "actor", "actors", "assignee", "assignees", "author", "avatarUrl",
    "avatar_url", "creator", "createdBy", "editor", "email",
    "lastEditedBy", "login", "mergedBy", "merged_by", "owner",
    "participants", "requestedReviewer", "requested_reviewer",
    "requested_reviewers", "requested_team", "requested_teams",
    "user", "users", "viewer",
}

dropped_identity_keys = []


def drop_identity_fields(node):
    if isinstance(node, dict):
        for key in node:
            if key in IDENTITY_KEYS:
                dropped_identity_keys.append(key)
        return {k: drop_identity_fields(v) for k, v in node.items() if k not in IDENTITY_KEYS}
    if isinstance(node, list):
        return [drop_identity_fields(v) for v in node]
    return node


def sanitize_owners(doc, owners):
    # Replace only the owner segment of the locator shapes detected above
    # (nameWithOwner values, repos/<o>/<r> and github.com/<o>/<r> URLs). A
    # bare `owner/` substring elsewhere — e.g. the repo segment of a URL
    # like github.com/ruby/ruby — is ordinary content and stays recorded.
    doc = scrub_credential_params(doc)
    text = json.dumps(doc)
    for owner in sorted(owners):
        escaped = re.escape(owner)
        text = re.sub(
            r"https?://api\.github\.com/repos/" + escaped + "/",
            "https://api.github.com/repos/" + EXTERNAL_OWNER + "/",
            text,
            flags=re.IGNORECASE,
        )
        text = re.sub(
            r"(https?://(?:www\.)?github\.com/)" + escaped + r"(/[A-Za-z0-9_.-]+)",
            r"\1" + EXTERNAL_OWNER + r"\2",
            text,
            flags=re.IGNORECASE,
        )
        text = text.replace('"nameWithOwner": "' + owner + "/", '"nameWithOwner": "' + EXTERNAL_OWNER + "/")
    return json.loads(text)


def sanitize_issue(doc):
    """REST issue payload projected to the mapping-relevant shape."""
    out = {
        "id": doc.get("id"),
        "node_id": doc.get("node_id"),
        "number": doc.get("number"),
        "title": doc.get("title"),
        "body": doc.get("body"),
        "state": doc.get("state"),
        "state_reason": doc.get("state_reason"),
        "created_at": doc.get("created_at"),
        "updated_at": doc.get("updated_at"),
        "closed_at": doc.get("closed_at"),
        "labels": [{"name": label["name"]} for label in doc.get("labels", [])],
        "milestone": (
            {"title": doc["milestone"]["title"]} if doc.get("milestone") else None
        ),
        "repository_url": doc.get("repository_url"),
        "issue_dependencies_summary": doc.get("issue_dependencies_summary"),
    }
    if "pull_request" in doc:
        pull = doc.get("pull_request") or {}
        out["pull_request"] = {
            "url": pull.get("url"),
            "html_url": pull.get("html_url"),
            "merged_at": pull.get("merged_at"),
        }
        out["draft"] = doc.get("draft")
    return out


def parse_included(name):
    """Parse `gh api -i` output into (status, body)."""
    text = load_raw(name)
    head, _, body = text.partition("\r\n\r\n")
    if not body:
        head, _, body = text.partition("\n\n")
    status_line = head.splitlines()[0]
    match = re.match(r"HTTP/\S+\s+(\d+)", status_line)
    status = int(match.group(1)) if match else 0
    return status, json.loads(body) if body else None


# --- REST issue payloads ---------------------------------------------------
REST_ISSUES = {
    "rest_issue_13.json": "rest-issue.json",
    "rest_issue_16.json": "rest-issue-16.json",
    "rest_issue_23.json": "rest-issue-23.json",
    "rest_issue_12.json": "rest-issue-12.json",
    "rest_issue_14.json": "rest-issue-14.json",
    "rest_issue_15.json": "rest-issue-15.json",
    "rest_pr_35.json": "rest-pr-payload.json",
    "rest_pr_1.json": "rest-pr-merged-1.json",
    "rest_issue_empty_body.json": "rest-issue-empty-body.json",
    "rest_issue_not_planned.json": "rest-issue-not-planned.json",
    "rest_issue_duplicate.json": "rest-issue-duplicate.json",
}

# Every capture the projections below read must exist: a missing input
# fails loudly here, before any fixture is written, instead of crashing
# mid-projection and leaving a partial fixture set behind.
required_raw = list(REST_ISSUES) + [
    "rest_pulls_35.json",
    "etag_first_headers.txt",
    "rest_etag_304.raw",
    "rest_deps_13_blocked_by.json",
    "rest_deps_13_blocking.json",
    "rest_error_401.status",
    "rest_error_401.json",
    "rest_error_404.raw",
    "pagination_rest_headers.txt",
    "graphql_issue_13.json",
    "graphql_issue_10.json",
    "graphql_issue_8.json",
    "graphql_issue_12.json",
    "graphql_closed_reasons.json",
    "graphql_pr_number_1.json",
    "graphql_pagination.json",
    "graphql_cross_repo_745.json",
    "rest_timeline_10.json",
]
missing = [name for name in required_raw if not os.path.exists(os.path.join(RAW, name))]
if missing:
    sys.exit(f"missing probe captures: {', '.join(missing)} (re-run probe.sh)")

# Collect external owners across every captured input the projections
# consume — the same required_raw set existence-checked above — so all
# written fixtures use the same placeholder set and no projected surface
# can carry an unredacted owner. JSON captures are walked as documents;
# text captures (headers, raw bodies, statuses) are scanned as strings.
all_owners = set()
for raw_name in required_raw:
    doc = load(raw_name) if raw_name.endswith(".json") else load_raw(raw_name)
    all_owners |= external_owners_in(doc)

written = []


def write(name, doc):
    doc = sanitize_owners(drop_identity_fields(doc), all_owners)
    with open(os.path.join(OUT, name), "w") as fh:
        json.dump(doc, fh, indent=1, ensure_ascii=False)
        fh.write("\n")
    written.append(name)


sanitized_issues = {}
for raw_name, out_name in REST_ISSUES.items():
    sanitized_issues[raw_name] = sanitize_issue(load(raw_name))
    write(out_name, sanitized_issues[raw_name])

# Native dependency endpoints (empty for every authorized issue).
write(
    "rest-dependencies.json",
    {
        "issue": 13,
        "blocked_by": load("rest_deps_13_blocked_by.json"),
        "blocking": load("rest_deps_13_blocking.json"),
    },
)

# Native dependency read shape: the item schema is the pinned OpenAPI
# `issue` schema; no authorized repository uses native dependencies, so
# the items are recorded REST issue payloads of real issues used to
# exercise the mapping shape: two in-scope targets (ttbc-dev/dan #12 and
# #23) and one out-of-scope target (cli/cli #15366).
write(
    "native-dependencies.json",
    {
        "note": "Item shape follows the pinned OpenAPI issue schema; no authorized repository has native issue dependencies (the live endpoints returned []). Items are recorded REST issue payloads of real issues used to exercise the mapping shape; the relation itself is synthetic.",
        "issue": 16,
        "blocked_by": [
            sanitized_issues["rest_issue_12.json"],
            sanitized_issues["rest_issue_23.json"],
            sanitized_issues["rest_issue_empty_body.json"],
        ],
        "blocking": [],
    },
)

# Read failure bodies with their recorded HTTP status.
status_401 = int(load_raw("rest_error_401.status").strip())
status_404, body_404 = parse_included("rest_error_404.raw")
write(
    "rest-errors.json",
    {
        "401": {"status": status_401, "body": load("rest_error_401.json")},
        "404": {"status": status_404, "body": body_404},
    },
)

# Pagination evidence: REST Link header + GraphQL pageInfo with a next page.
write(
    "pagination.json",
    {
        "rest_headers": load_raw("pagination_rest_headers.txt").splitlines(),
        "graphql_page_info": load("graphql_pagination.json")["data"]["repository"][
            "issue"
        ]["timelineItems"]["pageInfo"],
    },
)

# REST /pulls state fields: the /issues payload's pull_request object does
# not carry merged/draft, so the dedicated endpoint capture is the shape
# evidence for the pull-request state mapping.
pull_35 = load("rest_pulls_35.json")
write(
    "rest-pull-35.json",
    {
        "node_id": pull_35.get("node_id"),
        "number": pull_35.get("number"),
        "state": pull_35.get("state"),
        "draft": pull_35.get("draft"),
        "merged": pull_35.get("merged"),
        "merged_at": pull_35.get("merged_at"),
    },
)

# ETag conditional read evidence: the recorded weak ETag and the status
# the If-None-Match re-request returned. The value is per-representation;
# the fixture records the shape, not a stable tag.
etag_value = next(
    (
        line.split(":", 1)[1].strip()
        for line in load_raw("etag_first_headers.txt").splitlines()
        if line.lower().startswith("etag:")
    ),
    None,
)
status_304, _ = parse_included("rest_etag_304.raw")
write(
    "etag-conditional.json",
    {"issue": 13, "etag": etag_value, "if_none_match_status": status_304},
)

for raw_name, out_name in [
    ("graphql_issue_13.json", "graphql-issue-13.json"),
    ("graphql_issue_10.json", "graphql-associations.json"),
    ("graphql_issue_8.json", "graphql-issue-8.json"),
    ("graphql_issue_12.json", "graphql-issue-12.json"),
    ("graphql_closed_reasons.json", "graphql-closed-reasons.json"),
    ("graphql_pr_number_1.json", "graphql-pr-number-boundary.json"),
]:
    write(out_name, load(raw_name))

write("graphql-cross-repo-association.json", load("graphql_cross_repo_745.json"))

# REST timeline cross-referenced events projected to the mapping shape.
timeline = load("rest_timeline_10.json")
events = []
for event in timeline:
    if event.get("event") != "cross-referenced":
        continue
    source_issue = (event.get("source") or {}).get("issue") or {}
    events.append(
        {
            "event": "cross-referenced",
            "source": {
                "issue": {
                    "node_id": source_issue.get("node_id"),
                    "number": source_issue.get("number"),
                    "state": source_issue.get("state"),
                    "draft": source_issue.get("draft"),
                    "pull_request": (
                        {"merged_at": source_issue["pull_request"].get("merged_at")}
                        if source_issue.get("pull_request")
                        else None
                    ),
                }
            },
        }
    )
write(
    "rest-timeline-cross-referenced.json",
    {"issue": 10, "events": events},
)

print(f"wrote {len(written)} sanitized fixtures into {OUT}: {', '.join(sorted(written))}")
if dropped_identity_keys:
    # A dropped key means a probe queried an identity field — the second
    # line held, but the first line (probes must not request them) was
    # violated and should be fixed in the capture query.
    counts = sorted((k, dropped_identity_keys.count(k)) for k in set(dropped_identity_keys))
    print("dropped identity-bearing keys:", ", ".join(f"{k} x{n}" for k, n in counts))
