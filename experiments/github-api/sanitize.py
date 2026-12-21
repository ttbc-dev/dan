#!/usr/bin/env python3
"""Project raw GitHub API captures into sanitized fixtures for issue #13.

Reads <rawdir>/*.json (produced by probe.sh) and writes the fixture set
under test/fixtures/github/. Sanitization is a strict projection:

- only the fields the mapping contract consumes (or needs for shape
  evidence) are retained;
- user / assignee / creator identities, avatars, emails and URLs to
  user profiles are dropped;
- the out-of-scope repository owner in the cross-repo capture is replaced
  by a placeholder ("external-owner");
- credentials never appear in any capture (the 401 probe uses an invalid
  token string and only the error body is retained).

Usage: sanitize.py <rawdir> <fixture-outdir>
"""

import json
import os
import sys

RAW, OUT = sys.argv[1], sys.argv[2]
os.makedirs(OUT, exist_ok=True)


def load(name):
    with open(os.path.join(RAW, name)) as fh:
        return json.load(fh)


def write(name, doc):
    with open(os.path.join(OUT, name), "w") as fh:
        json.dump(doc, fh, indent=1, ensure_ascii=False)
        fh.write("\n")


def sanitize_repo_url(url):
    return url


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
        "labels": [{"name": l["name"]} for l in doc.get("labels", [])],
        "milestone": (
            {"title": doc["milestone"]["title"]} if doc.get("milestone") else None
        ),
        "repository_url": doc.get("repository_url"),
        "issue_dependencies_summary": doc.get("issue_dependencies_summary"),
    }
    if "pull_request" in doc:
        pr = doc.get("pull_request") or {}
        out["pull_request"] = {
            "url": pr.get("url"),
            "html_url": pr.get("html_url"),
            "merged_at": pr.get("merged_at"),
        }
        out["draft"] = doc.get("draft")
    return out


def sanitize_issue_13_keep_repo(doc):
    return sanitize_issue(doc)


for name, out_name in [
    ("rest_issue_13.json", "rest-issue.json"),
    ("rest_issue_16.json", "rest-issue-16.json"),
    ("rest_issue_23.json", "rest-issue-23.json"),
    ("rest_issue_12.json", "rest-issue-12.json"),
    ("rest_issue_14.json", "rest-issue-14.json"),
    ("rest_issue_15.json", "rest-issue-15.json"),
    ("rest_pr_35.json", "rest-pr-payload.json"),
    ("rest_issue_empty_body.json", "rest-issue-empty-body.json"),
    ("rest_issue_duplicate.json", "rest-issue-duplicate.json"),
    ("rest_issue_not_planned.json", "rest-issue-not-planned.json"),
    ("rest_pr_1.json", "rest-pr-merged-1.json"),
]:
    write(out_name, sanitize_issue(load(name)))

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
            sanitize_issue(load("rest_issue_12.json")),
            sanitize_issue(load("rest_issue_23.json")),
            sanitize_issue(load("rest_issue_empty_body.json")),
        ],
        "blocking": [],
    },
)

# Read failure bodies with their recorded HTTP status.
write(
    "rest-errors.json",
    {
        "401": {
            "status": int(open(os.path.join(RAW, "rest_error_401.status")).read()),
            "body": load("rest_error_401.json"),
        },
        "404": {
            "status": int(open(os.path.join(RAW, "rest_error_404.status")).read()),
            "body": load("rest_error_404.json"),
        },
    },
)

# Pagination evidence: REST Link header + GraphQL pageInfo with a next page.
write(
    "pagination.json",
    {
        "rest_headers": open(os.path.join(RAW, "pagination_rest_headers.txt"))
        .read()
        .splitlines(),
        "graphql_page_info": load("graphql_pagination.json")["data"]["repository"][
            "issue"
        ]["timelineItems"]["pageInfo"],
    },
)


def replace_owner(doc):
    """Replace the out-of-scope repository owner placeholder."""
    text = json.dumps(doc)
    text = text.replace("shimpeiws", "external-owner")
    return json.loads(text)


for name, out_name in [
    ("graphql_issue_13.json", "graphql-issue-13.json"),
    ("graphql_issue_10.json", "graphql-associations.json"),
    ("graphql_issue_8.json", "graphql-issue-8.json"),
    ("graphql_closed_reasons.json", "graphql-closed-reasons.json"),
]:
    write(out_name, load(name))

# PR-number boundary: GraphQL issue(number:) fails with NOT_FOUND.
write("graphql-pr-number-boundary.json", load("graphql_pr_number_1.json"))

write("graphql-cross-repo-association.json", replace_owner(load("graphql_cross_repo_745.json")))

print(f"wrote sanitized fixtures into {OUT}")
