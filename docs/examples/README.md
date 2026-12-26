# Dan v0.1 clean-start examples

These examples run from the repository root against a CRuby 3.4.x/4.0.x
checkout. They use only the frozen CLI (`docs/cli-v1.md`), the frozen
`dan.config/v1` grammar and the same selection Core; no example changes Core
or requires network access, credentials, an LLM or MCP.

```sh
RUBY=${RUBY:-ruby}   # or e.g. $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby
```

## 1. Selection profiles, priority versus Filter, and retained replay

Files:

- `docs/examples/selection/backlog.json` — one complete `dan.snapshot/v1`
  backlog with ready, unready, blocked, excluded, in-flight,
  completed-dependency and not-planned-dependency issues.
- `docs/examples/selection/config.yaml` — the shared `repository_policy` and
  three named profiles: `milestone`, `bug-fix` and `open-ended`.

Validate and run every profile:

```sh
$RUBY exe/dan validate-config --config docs/examples/selection/config.yaml

$RUBY exe/dan select --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile milestone

$RUBY exe/dan select --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile bug-fix

$RUBY exe/dan select --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile open-ended
```

Observed candidate order (and why):

| Profile | Candidate order | Explanation |
| --- | --- | --- |
| `milestone` | `I_crit`, `I_feat`, `I_ready_dep` | The Filter restricts scope to `milestone: v0.5`; Priority ranks critical first, then the milestone tier by `created_at` ascending. |
| `bug-fix` | `I_crit`, `I_bug_second`, `I_bug_outside` | The Filter restricts scope to `type:bug`; critical ranks first, then same-tier bugs by `created_at` descending. |
| `open-ended` | `I_crit`, `I_explicit`, `I_feat`, `I_ready_dep`, `I_bug_outside`, `I_bug_second` | No Filter. Priority retains out-of-milestone issues: critical first, then the explicitly designated issue identity, then `v0.5`, then remaining bugs by `created_at` ascending. |

Why each candidate is selected or not:

- `I_crit`, `I_feat`, `I_ready_dep`, `I_explicit`, `I_bug_outside` and
  `I_bug_second` are Ready and Available. `I_ready_dep` depends on the
  completed `I_dep_closed` and is therefore resolved.
- `I_unready` is missing `Acceptance Criteria` (and `Steps to Reproduce`).
- `I_blocked` depends on the open `I_dep_open` outside the milestone; Filter
  never narrows dependency observation, so it is still Blocked.
- `I_blocked_not_planned` depends on a `closed/not_planned` issue, which is
  not proof of completion under the default `completed_state_reasons`.
- `I_excluded` carries the standing `status:blocked` label.
- `I_inflight` has an open associated pull request.

Invocation overrides are whole-field replacements (profile -> invocation
precedence; `repository_policy` is never overridable):

```sh
# Replace the milestone Filter with an explicitly empty Filter: widens to
# repository_policy scope, but standing exclusions still apply.
$RUBY exe/dan select --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile milestone \
  --filter '{"all":[]}'

# Override the open-ended profile's Filter with a milestone condition;
# the profile's Priority still ranks the filtered candidates.
$RUBY exe/dan select --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile open-ended \
  --filter '{"milestone":"v0.5"}'
```

Explain a blocked, excluded or unready issue:

```sh
$RUBY exe/dan explain --issue acme/widgets#108 \
  --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile open-ended

$RUBY exe/dan explain --issue acme/widgets#113 \
  --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile open-ended
```

Retain the record and replay it offline (the replay applies the retained
snapshot and effective policy without refreshing or rerunning external rules):

```sh
TMP=$(mktemp -d)
$RUBY exe/dan select --snapshot docs/examples/selection/backlog.json \
  --config docs/examples/selection/config.yaml --profile open-ended \
  --sidecar "$TMP/selection-record.json" > "$TMP/select.json"
$RUBY exe/dan replay --record "$TMP/selection-record.json" > "$TMP/replay.json"
cmp "$TMP/select.json" "$TMP/replay.json"   # byte-identical canonical record
$RUBY exe/dan explain --issue acme/widgets#108 --record "$TMP/selection-record.json"
rm -rf "$TMP"
```

## 2. Differing issue formats and label conventions

Files:

- `docs/examples/alternate-format/backlog.json` — issues using `Problem`,
  `Definition of Done` and `Design decisions` headings with `kind:` /
  `priority:` labels instead of the `Acceptance Criteria` / `Steps to
  Reproduce` / `type:` / `severity:` convention.
- `docs/examples/alternate-format/config.yaml` — the same built-in rules
  adapted only through `params`, `when` conditions and profiles.

```sh
$RUBY exe/dan validate-config --config docs/examples/alternate-format/config.yaml

$RUBY exe/dan select --snapshot docs/examples/alternate-format/backlog.json \
  --config docs/examples/alternate-format/config.yaml --profile triage

$RUBY exe/dan select --snapshot docs/examples/alternate-format/backlog.json \
  --config docs/examples/alternate-format/config.yaml --profile changes

$RUBY exe/dan select --snapshot docs/examples/alternate-format/backlog.json \
  --config docs/examples/alternate-format/config.yaml --profile open-ended
```

Observed candidates:

- `triage` (`kind:bug` Filter): `A_bug`.
- `changes` (`kind:change` Filter): `A_change`.
- `open-ended` (no Filter): `A_bug`, then `A_change`; `A_unready` misses
  `Definition of Done` and is not selected.

No Core or schema change is involved: `required_section`,
`non_empty_section`, `required_label`, `checklist_resolved` and
`decisions_resolved` all accept the configured section names, labels and
applicability conditions.

## 3. Working external custom rule

Files:

- `docs/examples/custom-rule/backlog.json` — one approved feature, one
  feature missing the `Design Review` section, and one bug for which the
  feature-only custom rule is not applicable.
- `docs/examples/custom-rule/config.yaml` — registers
  `custom/design-approved` v1 as an explicit argv external process and
  evaluates it through the normal mandatory readiness rule list.
- `docs/examples/custom-rule/rules/design_guard.rb` — executable
  `dan.rule/v1` process. It reads one JSON request from stdin and checks the
  configured `Design Review` section for the exact `Status: approved` line.

```sh
$RUBY exe/dan validate-config --config docs/examples/custom-rule/config.yaml

$RUBY exe/dan select --snapshot docs/examples/custom-rule/backlog.json \
  --config docs/examples/custom-rule/config.yaml --profile feature

$RUBY exe/dan select --snapshot docs/examples/custom-rule/backlog.json \
  --config docs/examples/custom-rule/config.yaml --profile open-ended

$RUBY exe/dan explain --issue acme/widgets#202 \
  --snapshot docs/examples/custom-rule/backlog.json \
  --config docs/examples/custom-rule/config.yaml --profile feature
```

Observed results:

- `feature` selects only `I_design_ok`; `I_design_missing` fails
  `custom/design-approved` with `section_missing` and is not selected.
- Bounded Markdown regression test:
  `ruby docs/examples/custom-rule/test_design_guard.rb` (9 cases; a closing
  fence is only the marker plus optional spaces/tabs, so a trailing-info
  fence line such as ```` ```ruby ```` inside a fence never closes it).
- `open-ended` selects `I_design_ok` and `I_design_bug`; on the bug,
  `custom/design-approved` is recorded `SKIP` (`not_applicable`), not an
  implicit pass.
- The retained/replay path works because the rule uses no auxiliary facts
  (`inputs: []`): replay reuses the retained external result and does not
  spawn the rule again.

```sh
TMP=$(mktemp -d)
$RUBY exe/dan select --snapshot docs/examples/custom-rule/backlog.json \
  --config docs/examples/custom-rule/config.yaml --profile feature \
  --sidecar "$TMP/custom-record.json" > "$TMP/custom-select.json"
$RUBY exe/dan replay --record "$TMP/custom-record.json" > "$TMP/custom-replay.json"
cmp "$TMP/custom-select.json" "$TMP/custom-replay.json"
rm -rf "$TMP"
```

Custom-rule boundary notes:

- `argv` is literal (no shell); `./docs/examples/custom-rule/rules/design_guard.rb`
  is resolved by the OS relative to the process **current working directory**
  (run these examples from the repository root), and `argv[0]` contains `/`.
- `env_allowlist: [PATH]` is present only so the `/usr/bin/env ruby` shebang
  can resolve the example interpreter. The host clears the child environment
  and forwards only allowlisted names; `GITHUB_TOKEN`, `GH_TOKEN` and other
  credential names remain denied. The OS may still inject platform variables
  such as `__CF_USER_TEXT_ENCODING` on macOS; the contract asserts absence of
  Dan-held secrets and presence of allowlisted values, not exact environment
  equality.
- This mechanism is **not** a security sandbox: the executable inherits the
  ordinary OS permissions of the local user. A native release bundle does not
  ship a Ruby runtime; a user-authored custom rule supplies its own runtime
  (or uses an executable already present on the host).
- Replay uses the retained external result. Re-running `select` is a new
  evaluation, not guaranteed deterministic replay.

All examples above are also executed by
`experiments/release/verify_release.rb` and recorded in
`docs/results/2026-12-26-v0.1-release-evidence.md`.
