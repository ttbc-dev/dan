# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestSelectionService < Minitest::Test
  FIXTURES = File.expand_path("fixtures/selection", __dir__)
  REPO_A = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets").freeze
  REPO_B = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/parts").freeze
  AC_BODY = "## Objective\n\nDo it.\n\n## Acceptance Criteria\n\n- [x] Done"
  NO_AC_BODY = "## Objective\n\nOnly objective."

  def service
    Dan::Selection::Service
  end

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, name)))
  end

  def backlog_snapshot
    Dan::Domain::Loader.snapshot(fixture("backlog.json"))
  end

  def backlog_config
    fixture("config.json")
  end

  def issue_data(ident, repo: REPO_A, num: 1, labels: [], milestone: nil, body: AC_BODY,
                 state: "open", state_reason: nil, created: "2026-12-02T00:00:00Z",
                 in_flight: [], revision: nil, content_digest: nil)
    {
      "repository" => { "host" => repo.host, "repository" => repo.repository },
      "issue" => ident, "display_number" => num,
      "revision" => revision.nil? ? "rev-" + ident : revision,
      "content_digest" => content_digest || ("c" * 64),
      "title" => "Issue " + ident, "body" => body,
      "labels" => labels, "milestone" => milestone,
      "state" => state, "state_reason" => state_reason,
      "created_at" => created, "updated_at" => "2026-12-18T00:00:00Z",
      "in_flight" => in_flight
    }
  end

  def snapshot_data(issues:, edges: [], scope: [REPO_A], deps_cov: "complete",
                    issues_cov: "complete", in_flight_cov: "complete",
                    observed_at: "2026-12-19T00:00:00Z")
    complete = deps_cov == "complete" && issues_cov == "complete" && in_flight_cov == "complete"
    {
      "schema" => "dan.snapshot/v1",
      "observed_at" => observed_at,
      "source" => { "adapter" => "github", "version" => "1" },
      "scope" => scope.map { |r| { "host" => r.host, "repository" => r.repository } },
      "complete" => complete,
      "issues" => issues,
      "dependencies" => edges,
      "coverage" => { "issues" => issues_cov, "dependencies" => deps_cov, "in_flight" => in_flight_cov }
    }
  end

  def simple_config(rules: nil, profiles: {}, completed_state_reasons: ["completed"],
                    custom_rules: [])
    rules ||= [
      { "type" => "builtin/required_section", "version" => 1,
        "params" => { "section" => "Acceptance Criteria" }, "when" => nil }
    ]
    {
      "schema" => "dan.config/v1",
      "repository_policy" => {
        "readiness" => { "rules" => rules, "allow_empty" => rules.empty? },
        "dependencies" => {
          "strategies" => [{ "type" => "github_native" }],
          "completed_state_reasons" => completed_state_reasons
        },
        "custom_rules" => custom_rules
      },
      "selection_profiles" => profiles
    }
  end

  def edge_data(source, target, repo: REPO_A)
    {
      "source" => { "repository" => { "host" => repo.host, "repository" => repo.repository }, "issue" => source },
      "target" => { "repository" => { "host" => repo.host, "repository" => repo.repository }, "issue" => target },
      "target_ref" => nil,
      "origin" => "github_native"
    }
  end

  def identity(repo, ident)
    Dan::Domain::IssueIdentity.new(repository: repo, issue: ident)
  end

  def evaluation(record, ident)
    record.evaluations.find { |entry| entry.issue.identity.issue == ident }
  end

  def decode_roundtrip(record)
    doc = JSON.parse(JSON.generate(record.to_h))
    decoded = Dan::Selection.decode_record(doc)
    assert_equal record.digest, decoded.digest
    decoded
  end

  class StubHost
    attr_reader :calls

    def initialize(result: "PASS", missing: false, external: true, external_response: nil)
      @result = result
      @missing = missing
      @external = external
      @external_response = external_response
      @calls = []
    end

    def observe(request)
      @calls << request
      return Dan::Readiness::Observation.new(response: nil, external: nil) if @missing

      response = {
        "schema" => "dan.rule/v1", "message" => "response",
        "request_id" => request["request_id"], "rule" => request["rule"],
        "result" => @result, "reason_code" => "stub_ok", "reason" => nil,
        "evidence" => { "rule" => request["rule"]["id"], "issue" => request["issue"]["issue"] }
      }
      return Dan::Readiness::Observation.new(response: response, external: nil) unless @external

      external = {
        "executable" => {
          "id" => request["rule"]["id"], "version" => request["rule"]["version"]
        },
        "argv_digest" => "a" * 64,
        "input_digest" => "b" * 64,
        "response" => @external_response || response,
        "observation" => { "exit_status" => 0 }
      }
      Dan::Readiness::Observation.new(response: response, external: external)
    end
  end

  def custom_config(inputs: ["labels"])
    simple_config(
      rules: [
        { "type" => "custom/echo", "version" => 1, "params" => {}, "when" => nil }
      ],
      custom_rules: [
        {
          "id" => "custom/echo", "version" => 1,
          "argv" => ["/opt/rules/echo", "--flag"],
          "env_allowlist" => [], "inputs" => inputs,
          "limits" => {
            "max_request_bytes" => 65_536, "max_response_bytes" => 65_536,
            "max_wall_ms" => 30_000, "max_stderr_bytes" => 8192
          }
        }
      ]
    )
  end

  # INV-003, INV-006: end-to-end milestone profile over the backlog fixture.
  def test_end_to_end_milestone_profile
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )

    assert_nil result.failure
    record = result.record
    assert_equal %w[I_crit I_feat], record.candidates.map { |c| c.issue.identity.issue }
    assert_equal [0, 2], record.candidates.map(&:tier)
    assert_equal 9, record.evaluations.length
    assert_equal record.evaluations.length, record.evaluations.map { |e| e.issue.identity }.uniq.length

    crit = evaluation(record, "I_crit")
    assert_equal :eligible, crit.scope.result
    assert_equal :ready, crit.readiness.outcome
    assert_equal :resolved, crit.dependency.result
    assert_equal :available, crit.availability.result
    assert_equal 0, crit.priority.tier
    assert_equal 0, crit.priority.rule_index
    assert_equal true, crit.selected

    feat = evaluation(record, "I_feat")
    assert_equal :eligible, feat.scope.result
    assert_equal :resolved, feat.dependency.result
    assert_equal 2, feat.priority.tier
    assert_nil feat.priority.rule_index
    assert_equal true, feat.selected

    unready = evaluation(record, "I_unready")
    assert_equal :not_ready, unready.readiness.outcome
    assert_equal false, unready.selected
    assert_equal :fail, unready.readiness.rules.first.result

    blocked = evaluation(record, "I_blocked")
    assert_equal :blocked, blocked.dependency.result
    assert_equal ["incomplete_prerequisite"], blocked.dependency.reasons
    assert_equal ["I_dep_open"], blocked.dependency.blockers.map(&:issue)
    assert_equal false, blocked.selected

    excluded = evaluation(record, "I_excluded")
    assert_equal :ineligible, excluded.scope.result
    assert_equal ["standing_exclusion_label"], excluded.scope.reasons
    assert_equal :ready, excluded.readiness.outcome

    outside = evaluation(record, "I_bug_outside")
    assert_equal :ineligible, outside.scope.result
    assert_equal ["filter_no_match"], outside.scope.reasons
    assert_equal :ready, outside.readiness.outcome

    inflight = evaluation(record, "I_inflight")
    assert_equal :blocked, inflight.availability.result
    assert_equal ["active_in_flight"], inflight.availability.reasons

    dep_closed = evaluation(record, "I_dep_closed")
    assert_equal :ineligible, dep_closed.scope.result
    assert_equal :blocked, dep_closed.availability.result
    assert_equal ["issue_state_not_selectable"], dep_closed.availability.reasons

    decode_roundtrip(record)
  end

  # INV-003: bug-fix profile restricts by filter and orders differently.
  def test_end_to_end_bug_fix_profile
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "bug-fix", max_candidates: 2
    )

    assert_nil result.failure
    assert_equal %w[I_crit I_bug_outside],
                 result.record.candidates.map { |c| c.issue.identity.issue }
    assert_equal :ineligible, evaluation(result.record, "I_feat").scope.result
    decode_roundtrip(result.record)
  end

  # INV-003: open-ended profile uses defaults (no filter, no priority,
  # created_at ascending) and caps output only.
  def test_open_ended_profile_defaults
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "open-ended", max_candidates: 2
    )

    assert_nil result.failure
    assert_equal %w[I_bug_outside I_feat],
                 result.record.candidates.map { |c| c.issue.identity.issue }
    assert_equal [0, 0], result.record.candidates.map(&:tier)
    crit = evaluation(result.record, "I_crit")
    assert_equal 0, crit.priority.tier
    assert_nil crit.priority.rule_index
    assert_equal false, crit.selected
    decode_roundtrip(result.record)
  end

  # Profile switching on the same backlog changes candidates.
  def test_profile_switching_changes_candidates
    milestone = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    bug_fix = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "bug-fix", max_candidates: 2
    )

    refute_equal milestone.record.candidates.map { |c| c.issue.identity.issue },
                 bug_fix.record.candidates.map { |c| c.issue.identity.issue }
    refute_equal milestone.record.digest, bug_fix.record.digest
  end

  # INV-003: explicit issue priority never bypasses gates.
  def test_explicit_priority_never_bypasses_gates
    data = snapshot_data(
      issues: [
        issue_data("I_unready", num: 1, body: NO_AC_BODY),
        issue_data("I_ready", num: 2)
      ]
    )
    config = simple_config(
      profiles: {
        "p" => {
          "priority" => {
            "rules" => [
              { "when" => { "issue" => {
                "repository" => { "host" => "github.com", "repository" => "acme/widgets" },
                "issue" => "I_unready"
              } } },
              { "when" => { "label" => "type:feature" } }
            ],
            "order_by" => { "field" => "created_at", "direction" => "asc" }
          }
        }
      }
    )
    snapshot = Dan::Domain::Loader.snapshot(data)
    result = service.run(snapshot: snapshot, config: config, profile: "p", max_candidates: 2)

    assert_nil result.failure
    assert_equal ["I_ready"], result.record.candidates.map { |c| c.issue.identity.issue }
    assert_equal false, evaluation(result.record, "I_unready").selected
  end

  # INV-003: native and Markdown dependency representations produce the
  # same selection semantics.
  def test_dependency_representations_equivalent
    markdown_body = "## Objective\n\nx\n\n## Acceptance Criteria\n\n- [x] Done\n\n" \
                    "## Dependencies\n\n- #2"
    data = snapshot_data(
      issues: [
        issue_data("I_a", num: 1, body: AC_BODY),
        issue_data("I_a_md", num: 3, body: markdown_body),
        issue_data("I_b", num: 2, state: "closed", state_reason: "completed")
      ]
    )
    base = Dan::Domain::Loader.snapshot(data)
    native_policy = Dan::Policy::DependencyPolicy.new(
      strategies: [Dan::Policy::DependencyStrategy.new(type: :github_native, section: nil, absent: nil)],
      completed_state_reasons: ["completed"]
    )
    markdown_policy = Dan::Policy::DependencyPolicy.new(
      strategies: [Dan::Policy::DependencyStrategy.new(type: :markdown_section, section: "Dependencies", absent: :empty)],
      completed_state_reasons: ["completed"]
    )
    native_ref = Dan::Dependency::Extract::NativeRef.new(
      source: identity(REPO_A, "I_a"), host: "github.com", repository: "acme/widgets",
      number: 2, raw: "#2"
    )
    native_edges = Dan::Dependency::Extract.run(
      issues: base.issues, scope: base.scope, policy: native_policy, native_refs: [native_ref]
    ).edges
    markdown_edges = Dan::Dependency::Extract.run(
      issues: base.issues, scope: base.scope, policy: markdown_policy
    ).edges

    native_snapshot = Dan::Domain::Loader.snapshot(data.merge("dependencies" => native_edges.map { |e| edge_hash(e) }))
    markdown_snapshot = Dan::Domain::Loader.snapshot(data.merge("dependencies" => markdown_edges.map { |e| edge_hash(e) }))

    config = simple_config
    native_result = service.run(snapshot: native_snapshot, config: config, max_candidates: 3)
    markdown_result = service.run(snapshot: markdown_snapshot, config: config, max_candidates: 3)

    assert_equal native_result.record.candidates.map { |c| c.issue.identity.issue }.sort,
                 markdown_result.record.candidates.map { |c| c.issue.identity.issue }.sort
    assert_equal :resolved, evaluation(native_result.record, "I_a").dependency.result
    assert_equal :resolved, evaluation(markdown_result.record, "I_a_md").dependency.result
  end

  def edge_hash(edge)
    {
      "source" => identity_hash(edge.source),
      "target" => edge.target && identity_hash(edge.target),
      "target_ref" => edge.target_ref,
      "origin" => edge.origin
    }
  end

  def identity_hash(identity)
    {
      "repository" => {
        "host" => identity.repository.host, "repository" => identity.repository.repository
      },
      "issue" => identity.issue
    }
  end

  # INV-003: cycles, invalid targets, unobserved in-flight and active PRs
  # remain distinct stage outcomes.
  def test_cycles_unknown_and_inflight_distinct
    data = snapshot_data(
      issues: [
        issue_data("I_a"),
        issue_data("I_b"),
        issue_data("I_c"),
        issue_data("I_d", in_flight: nil),
        issue_data("I_e", in_flight: [
          { "kind" => "pull_request", "ref" => "PR_1", "state" => "open" }
        ])
      ],
      edges: [
        edge_data("I_a", "I_b"),
        edge_data("I_b", "I_a"),
        {
          "source" => { "repository" => { "host" => "github.com", "repository" => "acme/widgets" }, "issue" => "I_c" },
          "target" => nil, "target_ref" => "ghost#99", "origin" => "github_native"
        }
      ]
    )
    snapshot = Dan::Domain::Loader.snapshot(data)
    result = service.run(snapshot: snapshot, config: simple_config, max_candidates: 5)

    assert_nil result.failure
    record = result.record
    assert_equal :blocked, evaluation(record, "I_a").dependency.result
    assert_equal ["cyclic_prerequisite"], evaluation(record, "I_a").dependency.reasons
    assert_equal :blocked, evaluation(record, "I_b").dependency.result
    assert_equal :unknown, evaluation(record, "I_c").dependency.result
    assert_equal ["unresolved_target"], evaluation(record, "I_c").dependency.reasons
    assert_equal :unknown, evaluation(record, "I_d").availability.result
    assert_equal ["in_flight_unobserved"], evaluation(record, "I_d").availability.reasons
    assert_equal :blocked, evaluation(record, "I_e").availability.result
    assert_equal ["active_in_flight"], evaluation(record, "I_e").availability.reasons
    assert_empty record.candidates
  end

  # INV-003: rule applicability/result algebra distinguished (SKIP is not
  # PASS); conditional rules apply per issue type.
  def test_readiness_rule_states_distinguished
    data = snapshot_data(
      issues: [
        issue_data("I_feature_ok", num: 1, labels: ["type:feature"]),
        issue_data("I_feature_bad", num: 2, labels: ["type:feature"], body: NO_AC_BODY),
        issue_data("I_bug_ok", num: 3, labels: ["type:bug"])
      ]
    )
    snapshot = Dan::Domain::Loader.snapshot(data)
    config = simple_config(
      rules: [
        { "type" => "builtin/required_section", "version" => 1,
          "params" => { "section" => "Acceptance Criteria" }, "when" => nil },
        { "type" => "builtin/required_label", "version" => 1,
          "params" => { "label" => "type:feature" }, "when" => { "label" => "type:feature" } }
      ]
    )
    result = service.run(snapshot: snapshot, config: config, max_candidates: 3)

    assert_nil result.failure
    ok = evaluation(result.record, "I_feature_ok")
    assert_equal :ready, ok.readiness.outcome
    assert_equal :applicable, ok.readiness.rules[1].applicability
    assert_equal :pass, ok.readiness.rules[1].result

    bad = evaluation(result.record, "I_feature_bad")
    assert_equal :not_ready, bad.readiness.outcome
    assert_equal :fail, bad.readiness.rules[0].result

    bug = evaluation(result.record, "I_bug_ok")
    assert_equal :ready, bug.readiness.outcome
    assert_equal :not_applicable, bug.readiness.rules[1].applicability
  end

  # INV-009: custom rules are observed only through the injected rule host.
  def test_custom_rule_through_injected_host
    data = snapshot_data(issues: [issue_data("I_a", labels: ["type:feature"])])
    snapshot = Dan::Domain::Loader.snapshot(data)
    facts = { identity(REPO_A, "I_a") => { "labels" => ["type:feature"] } }

    host = StubHost.new(result: "PASS")
    passed = service.run(
      snapshot: snapshot, config: custom_config, max_candidates: 1,
      rule_host: host, facts_by_issue: facts
    )
    assert_nil passed.failure
    assert_equal ["I_a"], passed.record.candidates.map { |c| c.issue.identity.issue }
    assert_equal 1, host.calls.length
    rule = evaluation(passed.record, "I_a").readiness.rules.first
    assert_equal :pass, rule.result
    assert_equal "custom/echo", rule.external.executable.id
    assert_equal "a" * 64, rule.external.argv_digest
    assert_equal "stub_ok", rule.external.response["reason_code"]
    decode_roundtrip(passed.record)

    failing_host = StubHost.new(result: "FAIL")
    failed = service.run(
      snapshot: snapshot, config: custom_config, max_candidates: 1,
      rule_host: failing_host, facts_by_issue: facts
    )
    assert_empty failed.record.candidates
    assert_equal :not_ready, evaluation(failed.record, "I_a").readiness.outcome

    missing_host = StubHost.new(missing: true)
    missing = service.run(
      snapshot: snapshot, config: custom_config, max_candidates: 1,
      rule_host: missing_host, facts_by_issue: facts
    )
    assert_empty missing.record.candidates
    assert_equal :unknown, evaluation(missing.record, "I_a").readiness.outcome
    assert_equal "rule_observation_missing",
                 evaluation(missing.record, "I_a").readiness.rules.first.reason_code

    no_host = service.run(
      snapshot: snapshot, config: custom_config, max_candidates: 1,
      rule_host: nil, facts_by_issue: facts
    )
    assert_equal :unknown, evaluation(no_host.record, "I_a").readiness.outcome
    assert_empty no_host.record.candidates
  end

  # INV-009: an unbound source (missing revision/content_digest) is
  # recorded but never selected.
  def test_unbound_source_never_selected
    data = snapshot_data(
      issues: [
        issue_data("I_bound", num: 1),
        issue_data("I_unbound", num: 2, revision: "placeholder", content_digest: "c" * 64)
      ]
    )
    unbound = data["issues"][1]
    unbound["revision"] = nil
    snapshot = Dan::Domain::Loader.snapshot(data)
    result = service.run(snapshot: snapshot, config: simple_config, max_candidates: 2)

    assert_nil result.failure
    assert_equal ["I_bound"], result.record.candidates.map { |c| c.issue.identity.issue }
    entry = evaluation(result.record, "I_unbound")
    refute_nil entry
    assert_equal false, entry.selected
    assert_equal :ready, entry.readiness.outcome
  end

  # INV-002: metadata-only changes keep the semantic digest; identical
  # inputs yield identical semantic bytes.
  def test_canonical_determinism_and_metadata_separation
    snapshot = backlog_snapshot
    config = backlog_config

    first = service.run(
      snapshot: snapshot, config: config, profile: "milestone", max_candidates: 2,
      operational: {
        "started_at" => "2026-12-19T00:00:00Z", "finished_at" => "2026-12-19T00:00:01Z",
        "duration_ms" => 1000, "request_ids" => ["req-1"], "environment" => "env-a"
      }
    )
    second = service.run(
      snapshot: snapshot, config: config, profile: "milestone", max_candidates: 2,
      operational: {
        "started_at" => "2026-12-20T10:00:00Z", "finished_at" => "2026-12-20T10:00:02Z",
        "duration_ms" => 2000, "request_ids" => ["req-2"], "environment" => "env-b"
      }
    )

    assert_equal first.record.digest, second.record.digest
    assert_equal first.record.semantic_h, second.record.semantic_h
    refute_equal first.record.to_h["operational"], second.record.to_h["operational"]

    # Observation timestamp change keeps the semantic digest too.
    data = JSON.parse(JSON.generate(fixture("backlog.json")))
    data["observed_at"] = "2026-12-25T12:34:56Z"
    shifted = Dan::Domain::Loader.snapshot(data)
    third = service.run(
      snapshot: shifted, config: config, profile: "milestone", max_candidates: 2
    )
    assert_equal first.record.digest, third.record.digest
  end

  # INV-002: set-like inputs (exclusions, facts map) are order-independent.
  def test_exclusions_and_facts_order_permutation
    data = snapshot_data(issues: [issue_data("I_a", labels: ["type:feature"])])
    snapshot = Dan::Domain::Loader.snapshot(data)
    e1 = Dan::Domain::IssueRef.new(identity: identity(REPO_A, "I_x"), display_number: 5)
    e2 = Dan::Domain::IssueRef.new(identity: identity(REPO_A, "I_y"), display_number: nil)
    key = identity(REPO_A, "I_a")

    facts_a = { key => { "labels" => ["type:feature"], "other" => "v" } }
    facts_b = { key => { "other" => "v", "labels" => ["type:feature"] } }
    forward = service.run(
      snapshot: snapshot, config: custom_config, max_candidates: 1,
      exclusions: [e1, e2], rule_host: StubHost.new, facts_by_issue: facts_a
    )
    backward = service.run(
      snapshot: snapshot, config: custom_config, max_candidates: 1,
      exclusions: [e2, e1], rule_host: StubHost.new, facts_by_issue: facts_b
    )

    assert_equal forward.record.digest, backward.record.digest
    assert_equal forward.record.exclusions.map { |r| r.identity.issue }, ["I_x", "I_y"]
  end

  # INV-004: invalid input is distinct from a valid empty selection.
  def test_invalid_input_and_failure_semantics
    empty = Dan::Domain::Loader.snapshot(snapshot_data(issues: []))
    ok = service.run(snapshot: empty, config: simple_config, max_candidates: 1)
    assert_nil ok.failure
    assert_empty ok.record.evaluations
    assert_empty ok.record.candidates
    refute_nil ok.record.digest
    decode_roundtrip(ok.record)

    snapshot = backlog_snapshot
    assert_raises(Dan::Schema::Error) do
      service.run(snapshot: snapshot, config: { "schema" => "dan.config/v1" }, max_candidates: 1)
    end
    assert_raises(Dan::Schema::Error) do
      service.run(snapshot: snapshot, config: backlog_config, profile: "missing", max_candidates: 1)
    end
    out_of_scope = Dan::Domain::IssueRef.new(
      identity: identity(REPO_B, "I_x"), display_number: 1
    )
    assert_raises(Dan::Schema::Error) do
      service.run(
        snapshot: snapshot, config: backlog_config, max_candidates: 1,
        exclusions: [out_of_scope]
      )
    end
    dup_ref = Dan::Domain::IssueRef.new(identity: identity(REPO_A, "I_x"), display_number: 1)
    dup_ref2 = Dan::Domain::IssueRef.new(identity: identity(REPO_A, "I_x"), display_number: 2)
    assert_raises(Dan::Schema::Error) do
      service.run(
        snapshot: snapshot, config: backlog_config, max_candidates: 1,
        exclusions: [dup_ref, dup_ref2]
      )
    end
    assert_raises(ArgumentError) do
      service.run(snapshot: snapshot, config: backlog_config, max_candidates: 0)
    end
    assert_raises(ArgumentError) do
      service.run(snapshot: snapshot, config: backlog_config, max_candidates: 33)
    end
    assert_raises(ArgumentError) do
      service.run(
        snapshot: snapshot, config: backlog_config, max_candidates: 1,
        operational: { "clock" => "now" }
      )
    end
    assert_raises(ArgumentError) do
      service.run(
        snapshot: snapshot, config: backlog_config, max_candidates: 1,
        retain_snapshot: false
      )
    end
    assert_raises(Dan::Schema::Error) do
      service.run(
        snapshot: snapshot, max_candidates: 1,
        config: simple_config(completed_state_reasons: ["done"])
      )
    end
  end

  # INV-004: incomplete observation coverage and priority invocation
  # failures are top-level failures with no record.
  def test_incomplete_observation_and_priority_failures
    incomplete_data = snapshot_data(
      issues: [issue_data("I_a")], deps_cov: "incomplete"
    )
    incomplete = Dan::Domain::Loader.snapshot(incomplete_data)
    failed = service.run(snapshot: incomplete, config: simple_config, max_candidates: 1)
    assert_nil failed.record
    assert_equal "incomplete_observation", failed.failure.reason_code
    assert_equal "incomplete", failed.failure.detail["coverage"]["dependencies"]

    unknown_labels = snapshot_data(issues: [issue_data("I_a", labels: nil)])
    snapshot = Dan::Domain::Loader.snapshot(unknown_labels)
    mandatory_config = simple_config(
      profiles: {
        "p" => {
          "priority" => {
            "rules" => [
              { "when" => { "label" => "severity:critical" }, "mandatory" => true }
            ],
            "order_by" => { "field" => "created_at", "direction" => "asc" }
          }
        }
      }
    )
    mandatory_failure = service.run(
      snapshot: snapshot, config: mandatory_config, profile: "p", max_candidates: 1
    )
    assert_nil mandatory_failure.record
    assert_equal "mandatory_predicate_unknown", mandatory_failure.failure.reason_code
    assert_equal 0, mandatory_failure.failure.detail["rule_index"]
    assert_equal "I_a", mandatory_failure.failure.detail["identity"]["issue"]

    no_created = snapshot_data(issues: [issue_data("I_a", created: nil)])
    snapshot2 = Dan::Domain::Loader.snapshot(no_created)
    missing_fact = service.run(snapshot: snapshot2, config: simple_config, max_candidates: 1)
    assert_nil missing_fact.record
    assert_equal "missing_sort_fact", missing_fact.failure.reason_code
    assert_equal "I_a", missing_fact.failure.detail["identity"]["issue"]
  end

  # INV-005: retained-snapshot replay reuses retained external results and
  # never spawns; mismatches are reported distinctly.
  def test_retained_snapshot_replay
    data = snapshot_data(issues: [issue_data("I_a", labels: ["type:feature"])])
    snapshot = Dan::Domain::Loader.snapshot(data)
    facts = { identity(REPO_A, "I_a") => { "labels" => ["type:feature"] } }
    host = StubHost.new(result: "PASS")
    live = service.run(
      snapshot: snapshot, config: custom_config, max_candidates: 1,
      rule_host: host, facts_by_issue: facts,
      operational: { "started_at" => "2026-12-19T00:00:00Z", "request_ids" => ["req-9"] },
      policy_revision: "policy-7"
    )
    assert_nil live.failure
    record = live.record
    assert_equal "policy-7", record.policy.revision

    replayed = service.replay(record, facts_by_issue: facts)
    assert_nil replayed.failure
    assert_equal record.digest, replayed.record.digest
    assert_equal record.semantic_h, replayed.record.semantic_h
    assert_equal 1, host.calls.length # replay never consulted the live host

    mismatched = service.replay(record, facts_by_issue: {})
    refute_nil mismatched.failure
    assert_equal "replay_mismatch", mismatched.failure.reason_code
    assert_equal record.digest, mismatched.failure.detail["expected_digest"]
    refute_equal record.digest, mismatched.failure.detail["actual_digest"]

    ref_only = service.run(
      snapshot: snapshot, config: simple_config, max_candidates: 1,
      retain_snapshot: false, snapshot_ref: "snap-1"
    )
    assert_nil ref_only.failure
    assert_raises(ArgumentError) { service.replay(ref_only.record) }
  end

  # INV-007: retention and operational separation.
  def test_retention_and_operational_envelope
    snapshot = backlog_snapshot
    result = service.run(
      snapshot: snapshot, config: backlog_config, profile: "milestone", max_candidates: 2,
      operational: {
        "started_at" => "2026-12-19T00:00:00Z", "finished_at" => "2026-12-19T00:00:01Z",
        "duration_ms" => 1000, "request_ids" => ["req-1"], "environment" => "env-a"
      },
      policy_revision: "rev-1", snapshot_ref: "snapshot-ref-1"
    )
    record = result.record

    refute_nil record.snapshot.payload
    assert_equal snapshot.digest, record.snapshot.payload.digest
    assert_equal "snapshot-ref-1", record.snapshot.ref
    assert_equal "rev-1", record.policy.revision
    assert_equal "milestone", record.policy.profile

    effective = record.policy.effective
    assert_equal "dan.config/v1", effective["config"]["schema"]
    assert_equal "profile", effective["origins"]["filter"]
    assert_equal "profile", effective["origins"]["priority"]
    assert_equal ["severity:critical", "type:bug"],
                 effective["priority"]["rules"].map { |r| r["when"]["label"] }
    assert_equal({ "field" => "created_at", "direction" => "asc" },
                 effective["priority"]["order_by"])
    expected_digest = Dan::Schema::CanonicalJson.digest(
      "dan.effective-policy/v1:", effective
    )
    assert_equal expected_digest, record.policy.digest

    assert_equal ["dependency-github-native"], record.strategies.map(&:id)
    assert_equal 2, record.limits.max_candidates
    assert_equal "2026-12-19T00:00:00Z", record.operational.started_at
    assert_equal 1000, record.operational.duration_ms
    assert_equal ["req-1"], record.operational.request_ids
    decode_roundtrip(record)

    # The returned record is immutable end to end, operational envelope
    # included: its contents are deep-frozen copies while the caller's
    # objects stay untouched (INV-008's immutability test covers the
    # caller side).
    assert record.operational.request_ids.frozen?
    assert record.operational.request_ids.first.frozen?
    assert record.operational.started_at.frozen?
    assert record.operational.environment.frozen?
    assert_raises(FrozenError) { record.operational.request_ids << "req-x" }

    ref_only = service.run(
      snapshot: snapshot, config: backlog_config, profile: "milestone", max_candidates: 2,
      retain_snapshot: false, snapshot_ref: "snap-1"
    )
    assert_nil ref_only.record.snapshot.payload
    assert_equal "snap-1", ref_only.record.snapshot.ref
    decode_roundtrip(ref_only.record)
  end

  # INV-008: caller inputs are never mutated or frozen.
  def test_input_immutability
    config = JSON.parse(File.read(File.join(FIXTURES, "config.json")))
    snapshot = backlog_snapshot
    exclusions = [
      Dan::Domain::IssueRef.new(identity: identity(REPO_A, "I_x"), display_number: 5)
    ]
    facts = { identity(REPO_A, "I_crit") => { "labels" => ["type:bug"] } }
    operational = {
      "started_at" => "2026-12-19T00:00:00Z", "request_ids" => ["req-1"]
    }
    filter_override = { "label" => "type:bug" }
    config_before = JSON.generate(config)
    operational_before = JSON.generate(operational)
    snapshot_digest = snapshot.digest

    result = service.run(
      snapshot: snapshot, config: config, profile: "milestone",
      filter: filter_override, max_candidates: 2, exclusions: exclusions,
      facts_by_issue: facts, operational: operational
    )

    assert_nil result.failure
    assert_equal config_before, JSON.generate(config)
    assert_equal operational_before, JSON.generate(operational)
    assert_equal snapshot_digest, snapshot.digest
    refute config.frozen?
    refute exclusions.frozen?
    refute facts.frozen?
    refute operational.frozen?
    refute filter_override.frozen?
    refute operational["request_ids"].frozen?
  end

  # FIND-001: replay reproduces records produced with a non-nil profile
  # filter and priority, and with explicit invocation overrides.
  def test_replay_with_profile_filter_and_priority
    snapshot = backlog_snapshot
    config = backlog_config

    profiled = service.run(
      snapshot: snapshot, config: config, profile: "milestone", max_candidates: 2
    )
    assert_nil profiled.failure
    refute_nil profiled.record.policy.effective["filter"]
    refute_nil profiled.record.policy.effective["priority"]
    replayed = service.replay(profiled.record)
    assert_nil replayed.failure
    assert_equal profiled.record.digest, replayed.record.digest
    assert_equal profiled.record.semantic_h, replayed.record.semantic_h

    overridden = service.run(
      snapshot: snapshot, config: config, profile: "milestone",
      filter: { "label" => "type:bug" },
      priority: {
        "rules" => [{ "when" => { "label" => "severity:critical" }, "mandatory" => true }],
        "order_by" => { "field" => "created_at", "direction" => "desc" }
      },
      max_candidates: 2
    )
    assert_nil overridden.failure
    assert_equal "invocation", overridden.record.policy.effective["origins"]["filter"]
    assert_equal "invocation", overridden.record.policy.effective["origins"]["priority"]
    assert_equal true,
                 overridden.record.policy.effective["priority"]["rules"][0]["mandatory"]
    replayed_override = service.replay(overridden.record)
    assert_nil replayed_override.failure
    assert_equal overridden.record.digest, replayed_override.record.digest
  end

  # FIND-002: replay applies the same facts-map validation as run, so an
  # invalid facts map is an input error (ArgumentError), not a drift.
  def test_replay_rejects_invalid_facts_map
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    assert_raises(ArgumentError) do
      service.replay(result.record, facts_by_issue: { "I_crit" => { "labels" => [] } })
    end
  end

  # A tampered retained effective policy is rejected fail-closed.
  def test_replay_rejects_malformed_effective_policy
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )

    no_origins = tampered_record(result.record) { |doc| doc.delete("origins") }
    assert_raises(Dan::Schema::Error) { service.replay(no_origins) }

    bad_filter = tampered_record(result.record) do |doc|
      doc["filter"] = { "bad_condition_key" => true }
    end
    assert_raises(Dan::Schema::Error) { service.replay(bad_filter) }
  end

  # A retained non-null profile must name a profile the retained config
  # actually defines — the same contract a live run applies through
  # Policy::Resolver. A tampered record fails closed.
  def test_replay_rejects_unknown_retained_profile
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )

    ghost = tampered_record(result.record) { |doc| doc["profile"] = "ghost" }
    error = assert_raises(Dan::Schema::Error) { service.replay(ghost) }
    assert_includes error.violations.map(&:code), "unknown selection profile"

    non_string = tampered_record(result.record) { |doc| doc["profile"] = 7 }
    assert_raises(Dan::Schema::Error) { service.replay(non_string) }
  end

  # A valid priority without order_by is retained without the key (null
  # violates dan.config/v1#/$defs/priority) and replays cleanly.
  def test_replay_priority_without_order_by
    config = simple_config(
      profiles: {
        "p" => {
          "priority" => {
            "rules" => [{ "when" => { "label" => "type:bug" } }]
          }
        }
      }
    )
    result = service.run(
      snapshot: backlog_snapshot, config: config, profile: "p", max_candidates: 2
    )
    assert_nil result.failure
    refute result.record.policy.effective["priority"].key?("order_by")

    replayed = service.replay(result.record)
    assert_nil replayed.failure
    assert_equal result.record.digest, replayed.record.digest
    assert_equal result.record.semantic_h, replayed.record.semantic_h
  end

  # A host response without optional external metadata retains only the
  # rule evaluation; no request-bound response or request_id is retained,
  # so replay cannot verify the issue projection or declared-input facts
  # the request id binds. The unbound outcome is never re-served: replay
  # fails closed with replay_mismatch.
  def test_replay_rejects_response_without_external_metadata
    data = snapshot_data(issues: [issue_data("I_a", labels: ["type:feature"])])
    snapshot = Dan::Domain::Loader.snapshot(data)

    host = StubHost.new(result: "PASS", external: false)
    live = service.run(
      snapshot: snapshot, config: custom_config(inputs: []), max_candidates: 1,
      rule_host: host
    )
    assert_nil live.failure
    rule = evaluation(live.record, "I_a").readiness.rules.first
    assert_equal :pass, rule.result
    assert_nil rule.external
    decode_roundtrip(live.record)

    replayed = service.replay(live.record)
    refute_nil replayed.failure
    assert_equal "replay_mismatch", replayed.failure.reason_code
    assert_equal live.record.digest, replayed.failure.detail["expected_digest"]
    assert_equal 1, host.calls.length # replay never consulted the live host
  end

  # A rule with declared inputs observed without external metadata has no
  # retained fact binding: the request id derives from facts the record
  # never kept, so the replay host must not serve the retained outcome —
  # the rule falls to UNKNOWN and replay reports replay_mismatch (fail
  # closed) even when the caller passes identical facts.
  def test_replay_fact_bound_request_fails_closed
    data = snapshot_data(issues: [issue_data("I_a", labels: ["type:feature"])])
    snapshot = Dan::Domain::Loader.snapshot(data)
    facts = { identity(REPO_A, "I_a") => { "labels" => ["type:feature"] } }

    host = StubHost.new(result: "PASS", external: false)
    live = service.run(
      snapshot: snapshot, config: custom_config, max_candidates: 1,
      rule_host: host, facts_by_issue: facts
    )
    assert_nil live.failure
    assert_nil evaluation(live.record, "I_a").readiness.rules.first.external
    assert_equal 1, host.calls.length

    same_facts = service.replay(live.record, facts_by_issue: facts)
    refute_nil same_facts.failure
    assert_equal "replay_mismatch", same_facts.failure.reason_code
    assert_equal live.record.digest, same_facts.failure.detail["expected_digest"]

    altered = service.replay(
      live.record,
      facts_by_issue: { identity(REPO_A, "I_a") => { "labels" => ["type:bug"] } }
    )
    assert_equal "replay_mismatch", altered.failure.reason_code

    # A retained outcome observed under non-empty facts is not served
    # to a fact-free replay request either: a rule declaring inputs
    # always emits a non-empty facts object (nil for unsupplied names),
    # so the gate stays closed even when replay supplies no facts.
    empty = service.replay(live.record, facts_by_issue: {})
    assert_equal "replay_mismatch", empty.failure.reason_code
  end

  # Replay checks the retained record's component shapes before
  # dereferencing them: a malformed retained component fails closed with
  # Schema::Error, never NoMethodError/TypeError.
  def test_replay_rejects_malformed_record_shape
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    record = result.record

    assert_raises(Dan::Schema::Error) { service.replay(record.with(policy: nil)) }
    assert_raises(Dan::Schema::Error) { service.replay(record.with(snapshot: nil)) }
    assert_raises(Dan::Schema::Error) { service.replay(record.with(evaluations: nil)) }
    assert_raises(Dan::Schema::Error) { service.replay(record.with(exclusions: "x")) }
    assert_raises(Dan::Schema::Error) do
      service.replay(record.with(exclusions: ["not-an-issue-ref"]))
    end

    nil_effective = record.with(policy: record.policy.with(effective: nil))
    assert_raises(Dan::Schema::Error) { service.replay(nil_effective) }
    array_effective = record.with(policy: record.policy.with(effective: []))
    assert_raises(Dan::Schema::Error) { service.replay(array_effective) }
    string_effective = record.with(policy: record.policy.with(effective: "x"))
    assert_raises(Dan::Schema::Error) { service.replay(string_effective) }

    # Deep shapes replay dereferences are checked too: the snapshot
    # payload, issue identities, readiness rules and external
    # executables fail closed rather than crashing inside ReplayHost.
    bad_payload = record.with(snapshot: record.snapshot.with(payload: "x"))
    assert_raises(Dan::Schema::Error) { service.replay(bad_payload) }

    entry = record.evaluations.first
    bad_issue = record.with(evaluations: [entry.with(issue: nil)])
    assert_raises(Dan::Schema::Error) { service.replay(bad_issue) }
    bad_identity = record.with(
      evaluations: [
        entry.with(issue: Dan::Domain::IssueRef.new(identity: nil, display_number: 1))
      ]
    )
    assert_raises(Dan::Schema::Error) { service.replay(bad_identity) }
    bad_exclusion = record.with(
      exclusions: [Dan::Domain::IssueRef.new(identity: nil, display_number: 1)]
    )
    assert_raises(Dan::Schema::Error) { service.replay(bad_exclusion) }

    nil_readiness = record.with(evaluations: [entry.with(readiness: nil)])
    assert_raises(Dan::Schema::Error) { service.replay(nil_readiness) }
    bad_rule = record.with(
      evaluations: [
        entry.with(readiness: entry.readiness.with(rules: ["x"]))
      ]
    )
    assert_raises(Dan::Schema::Error) { service.replay(bad_rule) }
    bad_external = Dan::Selection::RuleEvaluation.new(
      rule_id: "dan.rule/custom", rule_version: "1", applicability: :applicable,
      result: :pass, reason_code: nil, evidence: nil, config: {},
      external: Dan::Selection::ExternalExecution.new(
        executable: nil, argv_digest: nil, input_digest: nil,
        response: { "request_id" => "req-1" }, observation: nil
      )
    )
    bad_exec = record.with(
      evaluations: [
        entry.with(readiness: entry.readiness.with(rules: [bad_external]))
      ]
    )
    assert_raises(Dan::Schema::Error) { service.replay(bad_exec) }
  end

  # Binding and selector fields replay echoes or dereferences are
  # wire-typed before use: a malformed binding fails closed with
  # Schema::Error, never TypeError from frozen_string or a
  # replay_mismatch that hides the malformed retained data.
  def test_replay_rejects_malformed_binding_fields
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    record = result.record
    malformed = [
      record.with(digest: 7),
      record.with(digest: "not-a-digest"),
      record.with(selector: record.selector.with(id: 7)),
      record.with(selector: record.selector.with(version: "1")),
      record.with(selector: record.selector.with(core_version: nil)),
      record.with(snapshot: record.snapshot.with(digest: 7)),
      record.with(snapshot: record.snapshot.with(digest: "not-a-digest")),
      record.with(snapshot: record.snapshot.with(ref: 7)),
      record.with(snapshot: record.snapshot.with(ref: "x" * 513)),
      record.with(policy: record.policy.with(revision: 7)),
      record.with(policy: record.policy.with(profile: 7)),
      record.with(policy: record.policy.with(digest: 7)),
      record.with(policy: record.policy.with(effective: [])),
      record.with(policy: record.policy.with(origins: nil)),
      record.with(policy: record.policy.with(
        origins: record.policy.origins.with(filter: :bogus)
      ))
    ]

    malformed.each do |bad|
      assert_raises(Dan::Schema::Error) { service.replay(bad) }
    end
  end

  # The snapshot binding digest must match the retained inline payload
  # it claims to bind: a digest-consistent record whose binding and
  # payload disagree is malformed retained data (Schema::Error), not a
  # digest mismatch.
  def test_replay_rejects_snapshot_binding_digest_mismatch
    record = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    ).record
    mismatched = record.with(snapshot: record.snapshot.with(digest: "0" * 64))
    assert_raises(Dan::Schema::Error) { service.replay(mismatched) }
  end

  # A retained rule outcome outside the result vocabulary makes the
  # record uncanonicalizable — Domain::Results.wire raises KeyError on
  # unknown symbols — so a crafted record fails closed with
  # Schema::Error during the self-integrity check, before ever reaching
  # ReplayHost.
  def test_replay_rejects_out_of_vocabulary_result
    data = snapshot_data(issues: [issue_data("I_a", labels: ["type:feature"])])
    snapshot = Dan::Domain::Loader.snapshot(data)

    host = StubHost.new(result: "PASS", external: false)
    live = service.run(
      snapshot: snapshot, config: custom_config(inputs: []), max_candidates: 1,
      rule_host: host
    )
    assert_nil live.failure

    entry = live.record.evaluations.first
    bogus = entry.readiness.rules.first.with(result: :bogus)
    crafted = live.record.with(
      evaluations: [entry.with(readiness: entry.readiness.with(rules: [bogus]))]
    )
    assert_raises(Dan::Schema::Error) { service.replay(crafted) }
  end

  # The record never aliases or freezes caller-owned strings: profile,
  # policy_revision and snapshot_ref land as service-owned frozen
  # copies, so mutating the caller's strings after the run neither
  # changes recorded content nor invalidates the digest.
  def test_run_isolates_caller_strings
    profile = +"milestone"
    revision = +"rev-mutable"
    snapshot_ref = +"snap-mutable"
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: profile, max_candidates: 2,
      policy_revision: revision, snapshot_ref: snapshot_ref
    )
    assert_nil result.failure
    record = result.record

    refute profile.frozen?
    refute revision.frozen?
    refute snapshot_ref.frozen?
    assert record.policy.profile.frozen?
    assert record.policy.revision.frozen?
    assert record.snapshot.ref.frozen?

    profile << "-mutated"
    revision << "-mutated"
    snapshot_ref << "-mutated"
    assert_equal "milestone", record.policy.profile
    assert_equal "rev-mutable", record.policy.revision
    assert_equal "snap-mutable", record.snapshot.ref
    assert_equal record.compute_digest, record.digest
  end

  # Exclusion refs land in the record as service-owned frozen copies
  # too: mutating a caller ref's strings after the run neither changes
  # recorded content nor invalidates the digest.
  def test_run_isolates_exclusion_refs
    host_str = +"github.com"
    repo_str = +"acme/widgets"
    issue_str = +"I_x"
    ref = Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(
        repository: Dan::Domain::RepositoryRef.new(
          host: host_str, repository: repo_str
        ),
        issue: issue_str
      ),
      display_number: 5
    )
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2, exclusions: [ref]
    )
    assert_nil result.failure
    kept = result.record.exclusions.first

    refute host_str.frozen?
    refute repo_str.frozen?
    refute issue_str.frozen?
    assert kept.identity.repository.host.frozen?
    assert kept.identity.repository.repository.frozen?
    assert kept.identity.issue.frozen?

    host_str << "-mutated"
    repo_str << "-mutated"
    issue_str << "-mutated"
    assert_equal "github.com", kept.identity.repository.host
    assert_equal "acme/widgets", kept.identity.repository.repository
    assert_equal "I_x", kept.identity.issue
    assert_equal result.record.compute_digest, result.record.digest
  end

  # run validates the deep shape of every exclusion ref before
  # canonical_exclusions! dereferences identity.repository: a malformed
  # ref raises ArgumentError, never NoMethodError.
  def test_run_rejects_malformed_exclusion_ref
    bad_identity = Dan::Domain::IssueRef.new(identity: nil, display_number: 1)
    assert_raises(ArgumentError) do
      service.run(
        snapshot: backlog_snapshot, config: backlog_config,
        max_candidates: 1, exclusions: [bad_identity]
      )
    end
    bad_repo = Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(repository: nil, issue: "I_x"),
      display_number: 1
    )
    assert_raises(ArgumentError) do
      service.run(
        snapshot: backlog_snapshot, config: backlog_config,
        max_candidates: 1, exclusions: [bad_repo]
      )
    end
  end

  # Replay applies the same exclusions contract as run: a retained
  # record carrying an out-of-scope or duplicate scoped exclusion
  # fails closed even when its digest was recomputed to match.
  def test_replay_applies_exclusions_contract
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    record = result.record

    out_of_scope = Dan::Domain::IssueRef.new(
      identity: identity(REPO_B, "I_x"), display_number: 1
    )
    assert_raises(Dan::Schema::Error) do
      service.replay(redigest(record.with(exclusions: [out_of_scope])))
    end

    dup = Dan::Domain::IssueRef.new(identity: identity(REPO_A, "I_x"), display_number: 1)
    dup2 = Dan::Domain::IssueRef.new(identity: identity(REPO_A, "I_x"), display_number: 2)
    assert_raises(Dan::Schema::Error) do
      service.replay(redigest(record.with(exclusions: [dup, dup2])))
    end
  end

  # Replay verifies the retained record's own integrity before trusting
  # its stored digest: derived content tampered under an unchanged
  # digest fails closed with replay_mismatch instead of passing and
  # being silently replaced by the recomputed record.
  def test_replay_rejects_tampered_record_content
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    record = result.record
    assert_nil service.replay(record).failure

    tampered_candidates = record.with(candidates: [])
    replayed = service.replay(tampered_candidates)
    assert_equal "replay_mismatch", replayed.failure.reason_code
    assert_equal record.digest, replayed.failure.detail["expected_digest"]
    refute_equal record.digest, replayed.failure.detail["actual_digest"]

    tampered_limits = record.with(limits: record.limits.with(max_candidates: 32))
    replayed = service.replay(tampered_limits)
    assert_equal "replay_mismatch", replayed.failure.reason_code

    tampered_scope = record.with(scope: [])
    replayed = service.replay(tampered_scope)
    assert_equal "replay_mismatch", replayed.failure.reason_code
  end

  # The service's deep copy of untrusted data is bounded: cyclic,
  # over-deep, or budget-exceeding structures fail closed with
  # Schema::Error, and shared acyclic structure is expanded per
  # occurrence so the copy always comes out a bounded tree.
  def test_copy_data_bounded_copy
    cyclic = { "a" => 1 }
    cyclic["self"] = cyclic
    assert_raises(Dan::Schema::Error) { service.copy_data(cyclic) }

    deep = {}
    34.times { deep = { "n" => deep } }
    assert_raises(Dan::Schema::Error) { service.copy_data(deep) }

    # Shared acyclic structure is expanded into a bounded tree, not
    # preserved: downstream traversals (assert_valid!, deep_freeze,
    # canonical digests) can never amplify a small DAG exponentially.
    leaf = { "v" => 1 }
    shared = [leaf]
    dag = { "a" => shared, "b" => shared }
    copied = service.copy_data(dag)
    refute_same copied["a"], copied["b"]
    assert_equal copied["a"], copied["b"]
    refute_same copied["a"], shared
    refute_same copied["a"].first, leaf

    # A DAG whose expansion passes the node budget fails closed: a
    # 20-level binary-sharing structure would otherwise traverse as
    # 2**20 nodes downstream.
    dag_deep = {}
    20.times { dag_deep = { "l" => dag_deep, "r" => dag_deep } }
    assert_raises(Dan::Schema::Error) { service.copy_data(dag_deep) }

    # Shared String leaves are charged by byte expansion too: a small
    # graph holding a large shared String cannot multiply copied memory
    # past MAX_COPY_NODES via node.dup per occurrence.
    shared_leaf = "x" * 100_000
    shared_string_graph = Array.new(1000) { shared_leaf }
    assert_raises(Dan::Schema::Error) { service.copy_data(shared_string_graph) }

    # Small sharing stays bounded and still copies each occurrence.
    small = "leaf"
    copied_strings = service.copy_data([small, small, small])
    refute_same copied_strings[0], copied_strings[1]

    # Zero-byte shared Strings still consume a node per occurrence: a
    # shared inner array of empty strings cannot be multiplied into
    # unbounded node.dup calls.
    empty = ""
    inner = Array.new(10_000) { empty }
    empty_graph = Array.new(10_000) { inner }
    assert_raises(Dan::Schema::Error) { service.copy_data(empty_graph) }

    # A cyclic caller input reaches the copy gate before schema
    # validation and fails closed there too.
    cyclic_config = { "schema" => "dan.config/v1" }
    cyclic_config["loop"] = cyclic_config
    assert_raises(Dan::Schema::Error) do
      service.run(snapshot: backlog_snapshot, config: cyclic_config, max_candidates: 1)
    end
  end

  # Live records do not alias rule config/evidence containers across
  # evaluations: the Engine copies each rule's params per evaluation, so
  # a valid live record's digest emit is tree-like and stays below the
  # shared-expansion cap.
  def test_evaluations_do_not_share_rule_config_containers
    data = snapshot_data(issues: [issue_data("I_a"), issue_data("I_b")])
    snapshot = Dan::Domain::Loader.snapshot(data)
    result = service.run(snapshot: snapshot, config: simple_config, max_candidates: 2)
    assert_nil result.failure

    configs = result.record.evaluations.map { |entry| entry.readiness.rules.first.config }
    assert_equal 2, configs.length
    refute_same configs[0], configs[1]
    refute_same configs[0]["section"], configs[1]["section"]

    evidences = result.record.evaluations.map { |entry| entry.readiness.rules.first.evidence }
    assert_equal 2, evidences.length
    refute_same evidences[0], evidences[1]
    refute_same evidences[0]["section"], evidences[1]["section"]
  end

  # Retained limits carry the same 1..32 contract run enforces: a
  # digest-consistent record with an out-of-range max_candidates is
  # malformed retained data and fails closed with Schema::Error before
  # reaching Priority.rank, never ArgumentError.
  def test_replay_rejects_out_of_range_limits
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    record = result.record

    [0, 33].each do |bad|
      crafted = redigest(record.with(limits: record.limits.with(max_candidates: bad)))
      assert_raises(Dan::Schema::Error) { service.replay(crafted) }
    end
  end

  # Dependency resolution runs once per execution over one shared
  # context (resolve_all), never once per observed issue — per-issue
  # context rebuilds would turn a maximum snapshot's cycle membership
  # graph traversal quadratic-to-cubic.
  def test_dependency_resolution_uses_single_context
    resolve = Dan::Dependency::Resolver.method(:resolve)
    build_context = Dan::Dependency::Resolver.method(:build_context)
    data = snapshot_data(
      issues: [
        issue_data("I_a", num: 1),
        issue_data("I_b", num: 2),
        issue_data("I_c", num: 3, state: "closed", state_reason: "completed")
      ],
      edges: [edge_data("I_a", "I_c"), edge_data("I_b", "I_a")]
    )
    snapshot = Dan::Domain::Loader.snapshot(data)

    per_issue = ->(*_args) { raise "per-issue Resolver.resolve called" }
    context_builds = 0
    counting = ->(*args) { context_builds += 1; build_context.call(*args) }
    Dan::Dependency::Resolver.define_singleton_method(:resolve) { |*args| per_issue.call(*args) }
    Dan::Dependency::Resolver.define_singleton_method(:build_context) { |*args| counting.call(*args) }
    result = service.run(snapshot: snapshot, config: simple_config, max_candidates: 2)

    assert_nil result.failure
    assert_equal 1, context_builds
    # I_b chains onto open I_a so it stays blocked; I_a and the closed
    # I_c resolve — the outcomes the shared context produced are still
    # the per-issue results the record expects.
    assert_equal :resolved, evaluation(result.record, "I_a").dependency.result
    assert_equal :blocked, evaluation(result.record, "I_b").dependency.result
    assert_equal :resolved, evaluation(result.record, "I_c").dependency.result
  ensure
    Dan::Dependency::Resolver.define_singleton_method(:resolve, resolve) if resolve
    Dan::Dependency::Resolver.define_singleton_method(:build_context, build_context) if build_context
  end

  # Generated digest strings are immutable end to end: the run record's
  # own digest and every retained binding digest are frozen service-owned
  # copies, so mutating the returned record cannot corrupt verification.
  def test_run_returns_frozen_digest_strings
    record = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    ).record

    [record.digest, record.snapshot.digest, record.policy.digest,
     record.snapshot.payload.digest].each do |digest|
      assert_predicate digest, :frozen?
    end
    assert_raises(FrozenError) { record.digest << "x" }
    assert_raises(FrozenError) { record.snapshot.digest << "x" }
    assert_raises(FrozenError) { record.policy.digest << "x" }
  end

  # Exclusion identities are canonicalized to UTF-8 just like
  # CanonicalJson emits them: valid non-ASCII bytes under an ASCII-8BIT
  # tag match the UTF-8 snapshot issue and duplicates across encoding tags
  # are still detected; invalid/non-ASCII-compatible strings fail closed
  # with Schema::Error instead of leaking an encoding/comparison error.
  def test_exclusions_canonicalize_identity_encodings
    data = snapshot_data(
      issues: [issue_data("I_あ", labels: ["type:feature"])]
    )
    snapshot = Dan::Domain::Loader.snapshot(data)

    binary_ref = Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(
        repository: Dan::Domain::RepositoryRef.new(
          host: "github.com".b, repository: "acme/widgets".b
        ),
        issue: "I_あ".b
      ),
      display_number: 1
    )
    result = service.run(
      snapshot: snapshot, config: simple_config, max_candidates: 1,
      exclusions: [binary_ref]
    )
    assert_nil result.failure
    kept = result.record.exclusions.first
    assert_equal Encoding::UTF_8, kept.identity.repository.host.encoding
    assert_equal Encoding::UTF_8, kept.identity.repository.repository.encoding
    assert_equal Encoding::UTF_8, kept.identity.issue.encoding
    assert_predicate kept.identity.issue, :frozen?
    blocked = evaluation(result.record, "I_あ")
    assert_equal :blocked, blocked.availability.result
    assert_includes blocked.availability.reasons, "caller_excluded_identity"

    utf8_ref = Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(repository: REPO_A, issue: "I_あ"),
      display_number: nil
    )
    binary_nil = Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(repository: REPO_A, issue: "I_あ".b),
      display_number: nil
    )
    assert_raises(Dan::Schema::Error) do
      service.run(
        snapshot: snapshot, config: simple_config, max_candidates: 1,
        exclusions: [utf8_ref, binary_nil]
      )
    end

    invalid_utf8 = Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(repository: REPO_A, issue: "\xFF".b),
      display_number: nil
    )
    assert_raises(Dan::Schema::Error) do
      service.run(
        snapshot: snapshot, config: simple_config, max_candidates: 1,
        exclusions: [invalid_utf8]
      )
    end

    utf16_ref = Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(
        repository: Dan::Domain::RepositoryRef.new(
          host: "github.com".encode(Encoding::UTF_16LE),
          repository: REPO_A.repository
        ),
        issue: "I_あ".encode(Encoding::UTF_16LE)
      ),
      display_number: nil
    )
    assert_raises(Dan::Schema::Error) do
      service.run(
        snapshot: snapshot, config: simple_config, max_candidates: 1,
        exclusions: [utf16_ref]
      )
    end
  end

  # The record contract treats external.response as opaque boundedJson:
  # a retained observation whose external metadata does not echo a
  # request-bound request_id cannot be matched to the request, so replay
  # fails closed with replay_mismatch instead of trusting an unbound
  # retained outcome.
  def test_replay_rejects_external_response_without_request_id
    data = snapshot_data(issues: [issue_data("I_a")])
    snapshot = Dan::Domain::Loader.snapshot(data)
    host = StubHost.new(result: "PASS")
    live = service.run(
      snapshot: snapshot, config: custom_config(inputs: []), max_candidates: 1,
      rule_host: host
    )
    assert_nil live.failure
    record = live.record
    rule = record.evaluations.first.readiness.rules.first
    refute_nil rule.external

    # A live host always retains the validated response under the
    # engine's echo contract, so an opaque response can only come from a
    # foreign or tampered record: swap the retained response for opaque
    # metadata without a request_id and redigest. Replay cannot bind it
    # to the recomputed request.
    tampered_rule = rule.with(
      external: rule.external.with(response: { "result" => "PASS" })
    )
    entry = record.evaluations.first
    tampered = redigest(record.with(evaluations: [
      entry.with(readiness: entry.readiness.with(rules: [tampered_rule]))
    ]))

    replayed = service.replay(tampered)
    refute_nil replayed.failure
    assert_equal "replay_mismatch", replayed.failure.reason_code
    assert_equal 1, host.calls.length # replay never consulted the live host
  end

  # Opaque external metadata whose request_id is missing, non-String,
  # empty or not an engine-issued "req-" + digest id cannot be matched
  # to a recomputed request: replay fails closed with replay_mismatch
  # instead of trusting an unbound retained outcome.
  def test_replay_rejects_foreign_or_missing_request_id
    data = snapshot_data(issues: [issue_data("I_a")])
    snapshot = Dan::Domain::Loader.snapshot(data)

    [nil, "", 42, "unrelated", "req-notadigest"].each do |bad_id|
      host = StubHost.new(result: "PASS")
      live = service.run(
        snapshot: snapshot, config: custom_config(inputs: []), max_candidates: 1,
        rule_host: host
      )
      assert_nil live.failure
      record = live.record
      rule = record.evaluations.first.readiness.rules.first
      refute_nil rule.external

      # The engine's echo contract keeps opaque external responses out
      # of live records, so the retained opaque metadata is injected as
      # a foreign/tampered record field and redigested before replay.
      meta = { "result" => "PASS" }
      meta["request_id"] = bad_id unless bad_id.nil?
      tampered_rule = rule.with(external: rule.external.with(response: meta))
      entry = record.evaluations.first
      tampered = redigest(record.with(evaluations: [
        entry.with(readiness: entry.readiness.with(rules: [tampered_rule]))
      ]))

      replayed = service.replay(tampered)
      refute_nil replayed.failure
      assert_equal "replay_mismatch", replayed.failure.reason_code
      assert_equal 1, host.calls.length
    end
  end

  # A tampered/redigested record that changes the retained snapshot issue
  # projection cannot replay the old request-bound external outcome
  # either: the recomputed request_id no longer matches the retained
  # external response id, so replay fails closed.
  def test_replay_rejects_tampered_issue_projection_with_request_bound_response
    data = snapshot_data(issues: [issue_data("I_a", labels: ["type:feature"])])
    snapshot = Dan::Domain::Loader.snapshot(data)
    host = StubHost.new(result: "PASS")
    live = service.run(
      snapshot: snapshot, config: custom_config(inputs: []), max_candidates: 1,
      rule_host: host
    )
    assert_nil live.failure
    record = live.record
    refute_nil record.evaluations.first.readiness.rules.first.external

    tampered_snapshot = JSON.parse(JSON.generate(record.snapshot.payload.to_h))
    tampered_snapshot["issues"][0]["title"] = "Tampered title"
    tampered_payload = Dan::Domain::Loader.snapshot(tampered_snapshot)
    tampered = redigest(record.with(
      snapshot: record.snapshot.with(
        digest: tampered_payload.digest, payload: tampered_payload
      )
    ))

    replayed = service.replay(tampered)
    refute_nil replayed.failure
    assert_equal "replay_mismatch", replayed.failure.reason_code
  end

  # A tampered/redigested record that changes the retained snapshot issue
  # projection cannot replay the old unbound external outcome: the
  # recomputed request_id no longer matches any retained observation, so
  # replay fails closed instead of silently reusing the old result.
  def test_replay_rejects_tampered_issue_projection_with_unbound_outcome
    data = snapshot_data(issues: [issue_data("I_a", labels: ["type:feature"])])
    snapshot = Dan::Domain::Loader.snapshot(data)
    host = StubHost.new(result: "PASS", external: false)
    live = service.run(
      snapshot: snapshot, config: custom_config(inputs: []), max_candidates: 1,
      rule_host: host
    )
    assert_nil live.failure
    record = live.record

    tampered_snapshot = JSON.parse(JSON.generate(record.snapshot.payload.to_h))
    tampered_snapshot["issues"][0]["title"] = "Tampered title"
    tampered_payload = Dan::Domain::Loader.snapshot(tampered_snapshot)
    tampered = redigest(record.with(
      snapshot: record.snapshot.with(
        digest: tampered_payload.digest, payload: tampered_payload
      )
    ))

    replayed = service.replay(tampered)
    refute_nil replayed.failure
    assert_equal "replay_mismatch", replayed.failure.reason_code
  end

  # The retained-record shape check must validate the wire types of
  # every field canonical_exclusions! dereferences or sorts on: an
  # in-scope ref whose identity fields are non-String (or whose
  # display_number is off-contract) would otherwise reach the sort's
  # Array comparison and raise ArgumentError instead of the documented
  # Schema::Error for malformed retained data.
  def test_replay_rejects_malformed_exclusion_ref_fields
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2,
      exclusions: [Dan::Domain::IssueRef.new(identity: identity(REPO_A, "I_x"), display_number: 5)]
    )
    record = result.record
    good = record.exclusions.first

    malformed = [
      Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(repository: REPO_A, issue: nil),
        display_number: nil
      ),
      Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(repository: REPO_A, issue: "I_y"),
        display_number: "three"
      ),
      Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(
          repository: Dan::Domain::RepositoryRef.new(host: REPO_A.host, repository: nil),
          issue: "I_z"
        ),
        display_number: 1
      )
    ]
    malformed.each do |bad|
      # A digest-consistent record now fails closed at the shape guard.
      # Before this fix the failure position was indefinite — the nil
      # issue crashed the canonical_exclusions! identity sort while the
      # others were caught later by record validation or the scope gate.
      crafted = redigest(record.with(exclusions: [good, bad]))
      assert_raises(Dan::Schema::Error) { service.replay(crafted) }
    end
  end

  # The retained snapshot payload is caller-controlled: a hand-built
  # Snapshot whose fields do not satisfy dan.snapshot/v1 is re-validated
  # against the wire contract before any stage dereferences it. Before
  # this fix, a canonicalizable-but-off-contract identity field (an
  # Integer host) reached the observed-issue identity sort and crashed
  # it (ArgumentError: comparison of Integer with String failed).
  def test_replay_rejects_malformed_snapshot_payload
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    record = result.record
    binding = record.snapshot

    issue = backlog_snapshot.issues.first
    bad_identity = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(host: 42, repository: "widgets"),
      issue: "I_x"
    )
    bad_ref = issue.ref.with(identity: bad_identity)
    bad_fields = backlog_snapshot.with(
      issues: [issue.with(ref: bad_ref)] + backlog_snapshot.issues[1..]
    )
    crafted = redigest(record.with(snapshot: binding.with(payload: bad_fields)))
    assert_raises(Dan::Schema::Error) { service.replay(crafted) }

    # A payload that cannot even serialize its wire form fails closed at
    # the same guard (it cannot carry a consistent digest either —
    # compute_digest embeds payload.to_h).
    unserializable =
      record.with(snapshot: binding.with(payload: backlog_snapshot.with(scope: "not-a-list")))
    assert_raises(Dan::Schema::Error) { service.replay(unserializable) }

    # Cyclic field content survives to_h as a reference and reaches the
    # wire re-validation's bounded traversal: it fails closed instead of
    # recursing without limit inside check_ref.
    cyclic_labels = []
    cyclic_labels << cyclic_labels
    cyclic_issue = issue.with(labels: cyclic_labels)
    cyclic_payload = backlog_snapshot.with(
      issues: [cyclic_issue] + backlog_snapshot.issues[1..]
    )
    cyclic_record = record.with(snapshot: binding.with(payload: cyclic_payload))
    assert_raises(Dan::Schema::Error) { service.replay(cyclic_record) }
  end

  # The retained snapshot payload is decoded through the same loader a
  # live snapshot passes — element shapes, scoped-identity uniqueness,
  # observed-edge endpoints and coverage agreement — and replay runs on
  # the loaded domain values. A hand-built Snapshot that merely
  # projects a valid wire document can no longer crash stage
  # evaluation, and a payload no loader could emit fails closed.
  def test_replay_decodes_snapshot_payload_through_loader
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    record = result.record
    binding = record.snapshot

    # A hybrid payload whose issues are plain schema-valid hashes
    # projects the same wire document the loader accepts; replay runs
    # on the decoded values and still verifies the same digest.
    hybrid = backlog_snapshot.with(
      issues: backlog_snapshot.issues.map(&:to_h)
    )
    replayed = service.replay(record.with(snapshot: binding.with(payload: hybrid)))
    assert_nil replayed.failure
    assert_equal record.digest, replayed.record.digest

    # Payloads no loader could emit fail closed with Schema::Error,
    # never NoMethodError.
    duplicate = backlog_snapshot.with(
      issues: backlog_snapshot.issues + [backlog_snapshot.issues.first]
    )
    assert_raises(Dan::Schema::Error) do
      service.replay(record.with(snapshot: binding.with(payload: duplicate)))
    end

    contradictory = backlog_snapshot.with(complete: false)
    assert_raises(Dan::Schema::Error) do
      service.replay(record.with(snapshot: binding.with(payload: contradictory)))
    end

    ghost_edge = backlog_snapshot.with(
      dependencies: backlog_snapshot.dependencies + [
        Dan::Domain::DependencyEdge.new(
          source: backlog_snapshot.issues.first.identity,
          target: identity(REPO_A, "I_ghost"),
          target_ref: nil, origin: "github_native"
        )
      ]
    )
    assert_raises(Dan::Schema::Error) do
      service.replay(record.with(snapshot: binding.with(payload: ghost_edge)))
    end
  end

  # The retained field origins must be ones Policy::Resolver can emit
  # for the retained values: filter and priority resolve from the
  # invocation, the named profile or the default — never
  # repository_policy — and a profile origin carries the named
  # profile's own field. A redigested record whose origins no live run
  # could have produced fails closed.
  def test_replay_rejects_inconsistent_policy_origins
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    record = result.record

    bad_origin = tampered_record(record) do |doc|
      doc["origins"]["filter"] = "repository_policy"
    end
    assert_raises(Dan::Schema::Error) { service.replay(bad_origin) }

    default_with_value = tampered_record(record) do |doc|
      doc["origins"]["filter"] = "default"
    end
    assert_raises(Dan::Schema::Error) { service.replay(default_with_value) }

    # A profile that carries the field resolves :profile, never
    # :default: claiming default + null under a profile that has a
    # priority is a combination no live run can emit.
    default_under_profile = tampered_record(record) do |doc|
      doc["priority"] = nil
      doc["origins"]["priority"] = "default"
    end
    assert_raises(Dan::Schema::Error) { service.replay(default_under_profile) }

    invocation_null = tampered_record(record) do |doc|
      doc["origins"]["filter"] = "invocation"
      doc["filter"] = nil
    end
    assert_raises(Dan::Schema::Error) { service.replay(invocation_null) }

    mismatched_profile = tampered_record(record) do |doc|
      doc["filter"] = { "all" => [] }
    end
    assert_raises(Dan::Schema::Error) { service.replay(mismatched_profile) }

    mismatched_priority = tampered_record(record) do |doc|
      doc["priority"] = nil
    end
    assert_raises(Dan::Schema::Error) { service.replay(mismatched_priority) }

    nil_profile = tampered_record(record) do |doc|
      doc["profile"] = nil
    end
    assert_raises(Dan::Schema::Error) { service.replay(nil_profile) }
  end

  # Retained content that cannot be canonicalized is malformed data: a
  # cyclic or over-deep semantic document reaches the digest emit's
  # bounded traversal and fails closed with Schema::Error instead of
  # overflowing the stack.
  def test_replay_rejects_non_canonicalizable_retained_content
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    record = result.record

    cyclic_doc = JSON.parse(JSON.generate(record.policy.effective))
    cyclic_doc["loop"] = cyclic_doc
    cyclic = record.with(policy: record.policy.with(effective: cyclic_doc))
    assert_raises(Dan::Schema::Error) { service.replay(cyclic) }

    deep_doc = JSON.parse(JSON.generate(record.policy.effective))
    deep = {}
    40.times { deep = { "n" => deep } }
    deep_doc["deep"] = deep
    over_deep = record.with(policy: record.policy.with(effective: deep_doc))
    assert_raises(Dan::Schema::Error) { service.replay(over_deep) }
  end

  # Retained rule config/evidence and external wire parts are opaque
  # boundedJson: they pass the shape guard's class checks but are hashed
  # as ReplayHost lookup keys and echoed into the recomputed record —
  # both unmemoized traversals. Copying bounds expansion before either
  # touches the retained objects.
  def test_replay_bounds_retained_rule_data
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    record = result.record
    entry = record.evaluations.first
    rule = entry.readiness.rules.first

    dag = { "label" => "x" }
    11.times { dag = { "all" => [dag, dag, dag] } }

    config_dag = rule.with(applicability: :applicable, config: dag)
    crafted = redigest(record.with(evaluations: [
      entry.with(readiness: entry.readiness.with(rules: [config_dag]))
    ]))
    assert_raises(Dan::Schema::Error) { service.replay(crafted) }

    evidence_dag = rule.with(applicability: :applicable, evidence: dag)
    crafted = redigest(record.with(evaluations: [
      entry.with(readiness: entry.readiness.with(rules: [evidence_dag]))
    ]))
    assert_raises(Dan::Schema::Error) { service.replay(crafted) }

    external_dag = rule.with(
      applicability: :applicable,
      external: Dan::Selection::ExternalExecution.new(
        executable: Dan::Selection::ExternalExecutable.new(id: "e", version: "1"),
        argv_digest: nil, input_digest: nil,
        response: { "request_id" => "req-" + ("a" * 64), "detail" => dag },
        observation: nil
      )
    )
    crafted = redigest(record.with(evaluations: [
      entry.with(readiness: entry.readiness.with(rules: [external_dag]))
    ]))
    assert_raises(Dan::Schema::Error) { service.replay(crafted) }
  end

  # The retained operational envelope is echoed into the recomputed
  # record: replay rebuilds it through the same bounded copy + freeze as
  # the run path, so the output record owns its fields and the caller's
  # objects stay unfrozen.
  def test_replay_rebuilds_retained_operational_envelope
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    ids = ["req-1", "req-2"]
    crafted = redigest(result.record.with(
      operational: Dan::Selection::OperationalEnvelope.new(
        started_at: "2026-12-20T00:00:00Z",
        finished_at: "2026-12-20T00:00:01Z",
        duration_ms: 1000, request_ids: ids, environment: "local"
      )
    ))
    replayed = service.replay(crafted)
    assert_nil replayed.failure
    assert replayed.record.operational.request_ids.frozen?
    refute ids.frozen?
  end

  # request_ids defaults to empty only when the key is omitted — an
  # explicit nil or wrong type is malformed input, not a rewriteable
  # default: operational is excluded from the selection digest, so
  # silently coercing it would let a malformed retained envelope replay
  # as a successful record with rewritten metadata.
  def test_request_ids_type_is_fail_closed
    assert_raises(Dan::Schema::Error) do
      service.run(
        snapshot: backlog_snapshot, config: backlog_config,
        profile: "milestone", max_candidates: 2,
        operational: { "request_ids" => false }
      )
    end

    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    [false, nil].each do |bad|
      crafted = result.record.with(
        operational: result.record.operational.with(request_ids: bad)
      )
      assert_raises(Dan::Schema::Error) { service.replay(crafted) }
    end

    omitted = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2,
      operational: { "environment" => "local" }
    )
    assert_empty omitted.record.operational.request_ids
  end

  # The trailing record schema assertion is skipped on early failure
  # paths (incomplete_observation, priority failures), so the envelope
  # must validate its wire types when it is built — the frozen contract
  # rejects invalid operational types on every path.
  def test_run_rejects_invalid_operational_on_early_failure_path
    incomplete = Dan::Domain::Loader.snapshot(
      snapshot_data(issues: [issue_data("I_a")], issues_cov: "incomplete")
    )
    [false, nil, "req-1"].each do |bad_ids|
      assert_raises(Dan::Schema::Error) do
        service.run(
          snapshot: incomplete, config: backlog_config, max_candidates: 2,
          operational: { "request_ids" => bad_ids }
        )
      end
    end
    assert_raises(Dan::Schema::Error) do
      service.run(
        snapshot: incomplete, config: backlog_config, max_candidates: 2,
        operational: { "duration_ms" => -1 }
      )
    end

    result = service.run(
      snapshot: incomplete, config: backlog_config, max_candidates: 2,
      operational: { "request_ids" => ["req-1"] }
    )
    assert_equal "incomplete_observation", result.failure.reason_code
  end

  # The snapshot copy node budget (containers, keys and scalar leaves)
  # covers the schema-maximum dan.snapshot/v1 document; derive the bound
  # from the schema so it cannot drift below a valid replay payload.
  def test_snapshot_copy_budget_covers_schema_maximum
    schema = Dan::Schema.document("dan.snapshot/v1")
    defs = schema["$defs"]
    # Formula below accounts for every property as required output; assert
    # the schema has no optional property that would make it an undercount.
    [schema, defs["observedIssue"], defs["repository"], defs["issueIdentity"],
     defs["inFlight"], defs["dependencyEdge"], defs["coverage"]].each do |node|
      assert_equal node["required"].sort, node["properties"].keys.sort
    end
    required = schema["properties"]
    max_issues = required["issues"]["maxItems"]
    max_edges = required["dependencies"]["maxItems"]
    max_scope = required["scope"]["maxItems"]
    max_labels = defs["observedIssue"]["properties"]["labels"]["anyOf"][1]["maxItems"]
    max_facts = defs["observedIssue"]["properties"]["in_flight"]["anyOf"][1]["maxItems"]

    repository_nodes = 1 + defs["repository"]["required"].length * 2
    identity_nodes = 1 + defs["issueIdentity"]["required"].length +
                     repository_nodes + 1
    fact_nodes = 1 + defs["inFlight"]["required"].length * 2
    labels_nodes = 1 + max_labels
    inflight_nodes = 1 + (max_facts * fact_nodes)
    simple_issue_values = defs["observedIssue"]["required"].length - 3
    issue_nodes = 1 + defs["observedIssue"]["required"].length +
                  repository_nodes + labels_nodes + inflight_nodes +
                  simple_issue_values
    edge_required = defs["dependencyEdge"]["required"].length
    edge_nodes = 1 + edge_required + (identity_nodes * 2) +
                 (edge_required - 2)
    scope_nodes = 1 + (max_scope * repository_nodes)
    issues_nodes = 1 + (max_issues * issue_nodes)
    edges_nodes = 1 + (max_edges * edge_nodes)
    source_nodes = 1 + 2 + 2
    coverage_nodes = 1 + 3 + 3
    top_keys = schema["properties"].length
    needed = 1 + top_keys + 3 + source_nodes + scope_nodes + issues_nodes +
             edges_nodes + coverage_nodes

    assert_operator Dan::Selection::Service::MAX_SNAPSHOT_COPY_NODES, :>=, needed
  end

  # A schema-valid dan.snapshot/v1 document legitimately exceeds the
  # generic copy bound (4096 issues x 32 in_flight facts + 8192 edges
  # reach ~190k container nodes): a record emitted by a valid live run
  # must replay, so the payload copy carries its own bound.
  def test_replay_replays_large_retained_snapshot
    facts = Array.new(32) { |k| { "kind" => "pull_request", "ref" => "PR_#{k}", "state" => "closed" } }
    issues = (1..2048).map { |n| issue_data("I_#{n}", num: n, in_flight: facts) }
    snapshot = Dan::Domain::Loader.snapshot(snapshot_data(issues: issues))
    record = service.run(
      snapshot: snapshot, config: backlog_config, max_candidates: 2
    ).record
    replayed = service.replay(record)
    assert_nil replayed.failure
    assert_equal record.digest, replayed.record.digest
  end

  # The copy-bound violation reports the bound actually applied — the
  # snapshot payload copy runs with MAX_SNAPSHOT_COPY_NODES, so a
  # constant 65536 detail would misreport the real limit.
  def test_copy_bound_violation_reports_applied_bound
    error = assert_raises(Dan::Schema::Error) do
      service.copy_data([[["a"], ["b"], ["c"]]], 0, {}, [4])
    end
    assert_equal 4, error.violations.first.detail
  end

  # A retained effective-policy filter is untrusted input: schema
  # validation walks it without memoization, so a shared-reference
  # condition DAG would amplify traversal exponentially. Copying must
  # bound expansion before any validation touches it.
  def test_replay_bounds_retained_condition_dag
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    doc = JSON.parse(JSON.generate(result.record.policy.effective))
    # Three shared references per level: expansion 3^11 ≈ 177k nodes
    # exceeds the copy budget while nesting depth stays within the
    # validator bound — only a bounded copy rejects this without
    # paying the expanded traversal.
    sub = { "label" => "type:bug" }
    11.times { sub = { "all" => [sub, sub, sub] } }
    doc["filter"] = sub
    crafted = result.record.with(policy: result.record.policy.with(effective: doc))
    assert_raises(Dan::Schema::Error) { service.replay(crafted) }
  end

  # Replay must not mutate the caller's retained record: every retained
  # effective-policy value handed to downstream traversals is a
  # service-owned copy, so deep_freeze inside execute never freezes
  # objects that belong to the input record.
  def test_replay_does_not_freeze_retained_effective_policy
    result = service.run(
      snapshot: backlog_snapshot, config: backlog_config,
      profile: "milestone", max_candidates: 2
    )
    doc = JSON.parse(JSON.generate(result.record.policy.effective))
    doc["filter"] = { "all" => [] }
    doc["origins"]["filter"] = "invocation"
    policy = result.record.policy.with(
      effective: doc,
      digest: Dan::Schema::CanonicalJson.digest("dan.effective-policy/v1:", doc),
      origins: result.record.policy.origins.with(filter: :invocation)
    )
    crafted = redigest(result.record.with(policy: policy))
    service.replay(crafted)
    refute doc["filter"].frozen?
    refute doc["profile"].frozen?
  end

  def redigest(record)
    base = record.with(digest: nil)
    base.with(digest: base.compute_digest)
  end

  def tampered_record(record)
    effective = JSON.parse(JSON.generate(record.policy.effective))
    yield effective
    policy = Dan::Selection::PolicyBinding.new(
      revision: record.policy.revision,
      profile: record.policy.profile,
      digest: Dan::Schema::CanonicalJson.digest("dan.effective-policy/v1:", effective),
      effective: Dan::Domain.deep_freeze(effective),
      origins: record.policy.origins
    )
    base = Dan::Selection::Record.new(
      selector: record.selector, snapshot: record.snapshot, policy: policy,
      scope: record.scope, coverage: record.coverage, exclusions: record.exclusions,
      strategies: record.strategies, evaluations: record.evaluations,
      candidates: record.candidates, limits: record.limits,
      digest: nil, operational: record.operational
    )
    Dan::Selection::Record.new(
      selector: base.selector, snapshot: base.snapshot, policy: base.policy,
      scope: base.scope, coverage: base.coverage, exclusions: base.exclusions,
      strategies: base.strategies, evaluations: base.evaluations,
      candidates: base.candidates, limits: base.limits,
      digest: base.compute_digest, operational: base.operational
    )
  end
end
