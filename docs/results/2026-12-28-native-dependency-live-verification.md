# Result: Live GitHub native issue dependency verification (issue #62)

Status: **PASS** for live GitHub-native issue dependency retrieval,
Markdown/native reconciliation, BLOCKED/selectability, observation
completeness and UNKNOWN handling on a dedicated private verification
repository. Live closed-issue unknown/null closure reasons, native list
pagination above one item and live multi-repository in-scope native
resolution remain **NOT RUN** (see below).

Issue: #62 — Verify live GitHub native issue dependencies.
Contracts: [github observation](../github-observation-v1.md),
[github source adapter](../github-source-adapter-v1.md),
[dependency extraction](../dependency-extraction-v1.md),
[dependency resolution](../dependency-resolution-v1.md).

## Reproduction

- Date: 2026-12-28 (UTC).
- Base commit: `1ed57235ba8cfc96e1311b319fc1bdecd3dd00d9`
  (`origin/main`, branch `issue-62-agent`).
- Host: macOS 26.7.1 (Darwin 25.6.0 arm64); `gh version 2.96.0 (2026-07-02)`;
  CRuby `4.0.10 (2026-11-19 revision a704b7cd95) +PRISM [arm64-darwin25]`.
- API: `https://api.github.com`, API version `2022-11-28`; ambient `gh`
  token (`gist, read:org, repo`) used read-only by Dan and never printed or
  recorded in output.
- Verification environment: two temporary **private** repositories created
  only for this verification under `ttbc-dev`:
  `<scratch-repo-a>` (opaque repository id `<repo-id-a>`) and
  `<scratch-repo-b>` (out-of-scope target). No real
  development issue, dependency, `ttbc-dev/dan` issue, production taisan
  state or unrelated repository was modified. The scratch repositories were
  closed/archived after verification; deletion requires a `delete_repo`
  token scope not present on the ambient credential (see Cleanup).

The scratch repository names and opaque repository/issue identifiers are
redacted to placeholders in the current tree. Reachable history retains the
original synthetic identifiers, which the maintainer accepted as
non-sensitive residual exposure (issue #69, 2026-12-29); no history rewrite
was needed.

Scratch fixture state:

| Issue | Body | Native dependency |
| --- | --- | --- |
| repo A #1 (`<issue-node-a1>`) | prerequisite, no Dependencies section | none |
| repo A #2 (`<issue-node-a2>`) | `## Objective`, `## Acceptance Criteria`, `## Dependencies` → `- #1` | blocked_by repo A #1 |
| repo A #3 (`<issue-node-a3>`) | `## Objective`, `## Acceptance Criteria` (no Dependencies section) | blocked_by repo B #1 |
| repo B #1 (`<issue-node-b1>`) | external prerequisite | none |

Setup (mutation limited to the scratch repositories; dependency API uses the
blocking issue's REST database id):

```sh
gh repo create <scratch-repo-a> --private \
  --description "Temporary verification repo for dan issue #62 (safe to delete)"
gh repo create <scratch-repo-b> --private \
  --description "External temp repo for dan issue #62 (safe to delete)"
gh issue create --repo <scratch-repo-a> \
  --title "Verification #62: prerequisite" --body $'## Objective\n\nTemporary prerequisite for issue #62 verification.\n\n## Acceptance Criteria\n\n- [x] Present'
gh issue create --repo <scratch-repo-a> \
  --title "Verification #62: dependent" --body $'## Objective\n\nTemporary dependent for issue #62 verification.\n\n## Acceptance Criteria\n\n- [x] Present\n\n## Dependencies\n\n- #1'
gh issue create --repo <scratch-repo-a> --title "Verification #62: dependent on out-of-scope issue" \
  --body $'## Objective\n\nTemporary issue with a native dependency on an external repository for issue #62 verification.\n\n## Acceptance Criteria\n\n- [x] Present'
gh issue create --repo <scratch-repo-b> --title "Verification #62: external prerequisite" \
  --body $'## Objective\n\nTemporary external prerequisite for issue #62 verification.\n\n## Acceptance Criteria\n\n- [x] Present'
gh api -X POST repos/<scratch-repo-a>/issues/2/dependencies/blocked_by \
  -F issue_id="$(gh api repos/<scratch-repo-a>/issues/1 --jq .id)"
gh api -X POST repos/<scratch-repo-a>/issues/3/dependencies/blocked_by \
  -F issue_id="$(gh api repos/<scratch-repo-b>/issues/1 --jq .id)"
```

Read-only Dan verification (script added in this issue) and state transitions
on the scratch prerequisite:

```sh
R4=$HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby

# #1 open: native, markdown, both, and both with absent: unknown
$R4 experiments/github-api/native_dependency_smoke.rb \
  <scratch-repo-a> --outdir /tmp/issue62-live-blocked

# #1 closed with state_reason=completed
gh api -X PATCH repos/<scratch-repo-a>/issues/1 \
  -f state=closed -f state_reason=completed
$R4 experiments/github-api/native_dependency_smoke.rb \
  <scratch-repo-a> --outdir /tmp/issue62-live-completed
```

The script runs three observations (`github_native`, `markdown_section` with
`section: Dependencies` / `absent: empty`, and both) plus both strategies with
`absent: unknown`; it prints sanitized snapshots/edges/resolver/selection
summaries, optional snapshot files for CLI use, and for every run a
`requests` summary recorded by the transport wrapper (`total` plus
`by_target` counts derived from request paths only, with no token,
headers, bodies or query strings). The CLI was also exercised with the
retained live snapshot, a minimal `dan.config/v1` (both strategies,
`allow_empty` readiness, default `completed` completion reason) and a
`--repo-map` binding `<scratch-repo-a>` to
`<repo-id-a>`. The exact temporary CLI input files were:

`/tmp/issue62-config.json`:

```json
{
  "schema": "dan.config/v1",
  "repository_policy": {
    "exclusions": { "labels": [], "issues": [] },
    "readiness": { "allow_empty": true, "rules": [] },
    "dependencies": {
      "strategies": [
        { "type": "github_native" },
        { "type": "markdown_section", "section": "Dependencies", "absent": "empty" }
      ],
      "completed_state_reasons": ["completed"]
    },
    "availability": { "selectable_states": ["open"] },
    "custom_rules": []
  },
  "selection_profiles": {
    "all": { "filter": null, "priority": null }
  }
}
```

`/tmp/issue62-repo-map.json`:

```json
{
  "<scratch-repo-a>": {
    "host": "github.com",
    "repository": "<repo-id-a>"
  }
}
```

The `requests` summaries (and the CLI rerun) were collected in a read-only
rerun against the archived scratch repositories after adding the recording
wrapper; the snapshot/selection digests and observed-state tables remain from
the original 2026-12-28 verification run.

```sh
$R4 exe/dan select --snapshot /tmp/issue62-live-blocked/snapshot-both.json \
  --config /tmp/issue62-config.json --repo-map /tmp/issue62-repo-map.json --profile all
$R4 exe/dan select --snapshot /tmp/issue62-live-completed/snapshot-both.json \
  --config /tmp/issue62-config.json --repo-map /tmp/issue62-repo-map.json --profile all
$R4 exe/dan explain --issue <scratch-repo-a>#2 \
  --snapshot /tmp/issue62-live-completed/snapshot-both.json \
  --config /tmp/issue62-config.json --repo-map /tmp/issue62-repo-map.json --profile all
```

## Observed results

| Check | Expected | Actual | Result |
| --- | --- | --- | --- |
| Native dependency list retrieval (REST) | non-empty `blocked_by`/`blocking` item array and matching issue summary | `GET /repos/.../issues/2/dependencies/blocked_by` returned one item for #1; `GET /repos/.../issues/1/dependencies/blocking` returned one item for #2; item has `id`, `node_id`, `number`, `repository_url`, `state`, `title`, `body` (OpenAPI issue schema); `issue_dependencies_summary` showed the relation (`#1` `blocking=1`, `#2` `total_blocked_by=1`, `#3` `blocked_by=1`) | PASS |
| Adapter native observation | non-empty native edge resolved to observed opaque issue identity | `github_native` policy observed edge `#2 -> #1` with `target_ref: null`, origin `github_native`, target opaque `<issue-node-a1>` (repo `<repo-id-a>`); snapshot schema valid, `complete: true`, coverage `issues/dependencies/in_flight` all `complete`, `token_leaked: false`; snapshot digest `ca58ab96...` (blocked state, native-only) | PASS |
| Markdown/native consistency | both strategies produce equivalent graph and resolution for same prerequisite | `#2` body declares `- #1`; markdown-only produced one edge `#2 -> #1` origin `markdown_section:Dependencies` targeting the same opaque issue; both-strategy snapshot retained two edges with distinct origins (`github_native`, `markdown_section:Dependencies`) and identical source/target; resolver blockers deduplicated to one `<issue-node-a1>`; resolved-edge set equality ignoring origin = `true` | PASS |
| BLOCKED by incomplete dependency | open prerequisite blocks dependent and prevents selection | while `#1` was open (`state_reason: null`, later live `reopened` after reopen), `#2` dependency result `blocked`, reasons `["incomplete_prerequisite"]`, blockers `[<issue-node-a1>]`, `selected: false`; both-policy selection candidates `[1]`; CLI `select` record digest `c2357d17...` | PASS |
| Selectability after completion | completed prerequisite makes dependent selectable | after `#1` closed with `state_reason: "completed"`, `#2` dependency result `resolved`, reasons `[]`, blockers `[]`, `selected: true`; both-policy selection candidates `[2]`; CLI `select` record digest `52663773...`; `explain #2` returned `selected: true` with dependency `RESOLVED` | PASS |
| Observation completeness (complete) | complete snapshot when native deps fully observed | `coverage: {issues: complete, dependencies: complete, in_flight: complete}`, `complete: true` for all three observations with one in-scope native dependency | PASS |
| UNKNOWN handling (unresolved native target) | unresolved target is UNKNOWN, never selected; foreign repo never fetched | `#3` native `blocked_by` item in repo B mapped to unresolved edge `target_ref: "<scratch-repo-b>#1"` with `target: null`; resolver `#3` = `unknown` reasons `["unresolved_target"]`, `selected: false`; the `native_only` run's `requests` summary recorded `total: 14` (8 in-scope repository REST + 6 GraphQL) with no target entry for the external repository, i.e. 0 requests to it (no foreign fetch); complete coverage remained true for resolved-edge UNKNOWN | PASS |
| Observation completeness (incomplete fail-closed) | unresolved extraction evidence marks dependencies incomplete and prevents selection | with `markdown_section` `absent: unknown` on issues without a Dependencies section, snapshot `coverage.dependencies = incomplete`, `complete: false`, digest `0fa14cd0...`; resolver returned `unknown` with `incomplete_dependency_coverage` for all issues (`#3` also `unresolved_target`); `Selection::Service.run` returned failure `incomplete_observation` with coverage detail and no record (never silently selected) | PASS |
| Supplemental — live `reopened` state_reason | open issue reopened retains reason verbatim | after reopening scratch `#1`, REST returned `state: open`, `state_reason: "reopened"`; snapshot mapped it verbatim and open state resolved BLOCKED (never promoted). Previously recorded as not observed live | PASS |

Observed snapshot/record digests (scratch state with #3 present; informational):

| Policy / state | Snapshot digest | Selection record digest |
| --- | --- | --- |
| native-only, #1 open | `ca58ab96bbdcf75dcb85a4adcab9ff05e0a23247c524a5f1e552edb42ead725e` | `f6ae5b8850506616c8d356b5a44e97da4749d48610eb87e00edefd9b1678a7e9` |
| markdown-only, #1 open | `7d6c2ca860b9168b54ff63828111b16f2b1189499f02b2147f3c95312464ac69` | `dc89ee4c304e04f1c5bba8ca02f34353d26c4e506e0960eb1404702e25466442` |
| both, #1 open | `c02cbe28444fde82bfbd6b7929dabf87be4c8b9649a6820fb683156451faf4bf` | `0ea15674012eee9c56aa19f15d6d46f9eb2949e8ca5918ffe3cbbea2466b6a3d` |
| both, #1 closed completed | `abfe5dff8a0b3379781a1abcbcf2a25d1ee79d610dc931568f782801c66a20f5` | `c5fd420bc2ecd4a47be1eea8f687a10ad9bd42f1519e97e41bb2a815e08729b9` |

CLI digests for the same retained snapshots were `c2357d17...` (blocked) and
`52663773...` (completed); this is the same Core path as direct
`Selection::Service.run`.

## NOT RUN

- **Live closed issue with unknown/null closure reason** (resolver
  `unknown_closure_reason`): GitHub close API produces `completed` /
  `not_planned` / `duplicate`; the `reopened` enum was observed on an open
  issue. Covered by recorded fixtures and resolver tests.
- **Native dependency list pagination above one item** (`per_page` / `Link`
  next page) and **more than one blocking item**: not exercised live with a
  non-empty list; pagination loops are covered by recorded fixtures/fake
  transport.
- **Live multi-repository authorized scope with an in-scope cross-repository
  native target resolved to an observed issue**: out-of-scope external target
  was verified unresolved and never fetched; in-scope cross-repository
  resolution is covered by fixtures.
- **Live native reverse edge where the blocking source was not in the initial
  issue list** (secondary native read path): both endpoints were fetched live
  and duplicate edges collapsed, but the source was already observed via the
  issue list; secondary native read is covered by fixtures.

## Cleanup

The scratch repositories `<scratch-repo-a>` and
`<scratch-repo-b>` are private and were archived
after all scratch issues were closed (`not_planned` for the temporary issues,
`#1` closed `completed` during the run). The ambient token scope
(`gist, read:org, repo`) could not delete repositories
(`DELETE /repos/{owner}/{repo}` returned 403 `Must have admin rights to
Repository`); a human with `delete_repo` scope can delete them to remove the
temporary verification environment. Their names and opaque identifiers are
redacted from the current source tree; historical commits retain them as
accepted non-sensitive synthetic test-repository identifiers.
