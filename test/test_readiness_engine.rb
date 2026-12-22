# frozen_string_literal: true

require_relative "test_helper"

class TestReadinessEngine < Minitest::Test
  Engine = Dan::Readiness::Engine
  RuleEntry = Dan::Policy::RuleEntry
  ReadinessPolicy = Dan::Policy::ReadinessPolicy
  RuleResult = Dan::Readiness::RuleResult
  Observation = Dan::Readiness::Observation
  RuleOutcome = Dan::Readiness::RuleOutcome

  REPO = { "host" => "github.com", "repository" => "opaque-repo-a" }.freeze

  # Injected external rule host stub: records every request and returns
  # whatever the block produces.
  class StubHost
    attr_reader :requests

    def initialize(&block)
      @block = block
      @requests = []
    end

    def observe(request)
      @requests << request
      @block.call(request)
    end
  end

  # A host whose observation method always raises.
  class RaisingHost
    def observe(_request)
      raise "boom"
    end
  end

  def issue(labels: ["type:bug"], milestone: "v0.5", issue_id: "I_kwDO_1", title: "t", body: "b")
    Dan::Domain::Issue.new(
      ref: Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(
          repository: Dan::Domain::RepositoryRef.new(
            host: REPO["host"], repository: REPO["repository"]
          ),
          issue: issue_id
        ),
        display_number: 7
      ),
      revision: "rev-1",
      content_digest: "a" * 64,
      title: title, body: body, labels: labels, milestone: milestone,
      state: :open, state_reason: nil,
      created_at: "2026-12-17T00:00:00Z", updated_at: "2026-12-17T00:00:00Z",
      in_flight: []
    )
  end

  def entry(type: "builtin/required_section", version: 1, params: { "section" => "Acceptance Criteria" }, when_condition: nil)
    RuleEntry.new(type: type, version: version, params: params, when: when_condition)
  end

  def readiness_policy(rules, allow_empty: false)
    ReadinessPolicy.new(rules: rules, allow_empty: allow_empty)
  end

  def custom_rule(id: "custom/design-approved", version: 1, inputs: ["approvals"], max_request_bytes: 65_536, max_response_bytes: 65_536)
    Dan::Policy::CustomRule.new(
      id: id, version: version,
      argv: ["/opt/rules/design-check", "--strict"],
      env_allowlist: ["RULES_HOME"],
      inputs: inputs,
      limits: Dan::Policy::RuleLimits.new(
        max_request_bytes: max_request_bytes, max_response_bytes: max_response_bytes,
        max_wall_ms: 30_000, max_stderr_bytes: 8192
      )
    )
  end

  def synthetic(applicability, result)
    RuleOutcome.new(
      rule_id: "builtin/required_section", rule_version: 1,
      applicability: applicability, result: result,
      reason_code: "synthetic", evidence: nil, config: {}, external: nil
    )
  end

  def response_for(request, result: "PASS", reason_code: "ok", evidence: nil)
    {
      "schema" => "dan.rule/v1",
      "message" => "response",
      "request_id" => request["request_id"],
      "rule" => request["rule"],
      "result" => result,
      "reason_code" => reason_code,
      "reason" => nil,
      "evidence" => evidence
    }
  end

  def custom_policy(rules, custom_rules, allow_empty: false)
    readiness_policy(rules, allow_empty: allow_empty)
  end

  # --- aggregation truth table -------------------------------------------

  def test_aggregate_truth_table_fail_outranks_unknown
    pass = synthetic(:applicable, :pass)
    fail = synthetic(:applicable, :fail)
    unknown = synthetic(:applicable, :unknown)
    rule_skip = synthetic(:applicable, :skip)
    not_applicable = synthetic(:not_applicable, :skip)
    contradictory = synthetic(:not_applicable, :pass)
    unknown_applicability = synthetic(:unknown, :unknown)

    table = [
      [[], false, :unknown],
      [[], true, :ready],
      [[pass], false, :ready],
      [[fail], false, :not_ready],
      [[unknown], false, :unknown],
      [[rule_skip], false, :unknown],
      [[not_applicable], false, :unknown],
      [[not_applicable], true, :ready],
      [[contradictory], true, :unknown],
      [[unknown_applicability], true, :unknown],
      [[pass, fail], false, :not_ready],
      [[pass, unknown], false, :unknown],
      [[fail, unknown], false, :not_ready],
      [[fail, unknown_applicability], false, :not_ready],
      [[fail, not_applicable], false, :not_ready],
      [[unknown, not_applicable], false, :unknown],
      [[pass, not_applicable], false, :ready],
      [[pass, rule_skip], false, :unknown],
      [[pass, pass], false, :ready],
      [[fail, fail], false, :not_ready],
      [[unknown, unknown], true, :unknown]
    ]

    table.each do |outcomes, allow_empty, expected|
      actual = Engine.aggregate(outcomes, allow_empty: allow_empty)
      label = outcomes.map { |o| [o.applicability, o.result] }
      assert_equal expected, actual, "aggregate(#{label.inspect}, allow_empty: #{allow_empty})"
    end
  end

  def test_aggregate_matches_frozen_record_fold
    pairs = [
      [:applicable, :pass], [:applicable, :fail], [:applicable, :unknown],
      [:applicable, :skip], [:not_applicable, :skip], [:not_applicable, :pass],
      [:unknown, :unknown], [:unknown, :skip], [:unknown, :pass]
    ]
    sequences = [[]]
    1.upto(3) do |length|
      pairs.repeated_permutation(length) { |combo| sequences << combo }
    end

    sequences.each do |combo|
      outcomes = combo.map { |app, res| synthetic(app, res) }
      records = combo.map do |app, res|
        Dan::Selection::RuleEvaluation.new(
          rule_id: "builtin/required_section", rule_version: 1,
          applicability: app, result: res,
          reason_code: "synthetic", evidence: nil, config: {}, external: nil
        )
      end
      [false, true].each do |opt_in|
        assert_equal Dan::Selection.readiness_aggregate(records, opt_in),
                     Engine.aggregate(outcomes, allow_empty: opt_in),
                     "parity for #{combo.inspect} allow_empty=#{opt_in}"
      end
    end
  end

  def test_rule_outcome_serializes_into_record_valid_rule_evaluation
    evaluator = ->(_issue, _params, _facts) { RuleResult.new(result: :pass, reason_code: "section_present", evidence: { "section" => "Acceptance Criteria" }) }
    assessment = Engine.evaluate(
      issue, readiness_policy([entry]),
      builtin_evaluators: { "builtin/required_section" => evaluator }
    )
    outcome = assessment.rules.first
    wire = {
      "rule_id" => outcome.rule_id,
      "rule_version" => outcome.rule_version,
      "applicability" => Dan::Domain::Results.wire(outcome.applicability),
      "result" => Dan::Domain::Results.wire(outcome.result),
      "reason_code" => outcome.reason_code,
      "evidence" => outcome.evidence,
      "config" => outcome.config
    }
    violations = Dan::Schema.check_ref("dan.selection-record/v1#/$defs/ruleEvaluation", wire)
    assert_empty violations, "rule outcome does not fit the record schema: #{violations.map(&:message).join('; ')}"
  end

  # --- applicability ------------------------------------------------------

  def test_applicability_unknown_is_not_skip
    calls = []
    evaluator = lambda do |_issue, _params, _facts|
      calls << true
      RuleResult.new(result: :pass, reason_code: "section_present", evidence: nil)
    end
    table = { "builtin/required_section" => evaluator }

    # match -> applicable -> rule invoked
    matched = Engine.evaluate(
      issue(labels: ["type:bug"]),
      readiness_policy([entry(when_condition: { "label" => "type:bug" })]),
      builtin_evaluators: table
    )
    assert_equal 1, calls.length
    assert_equal :applicable, matched.rules.first.applicability
    assert_equal :pass, matched.rules.first.result
    assert_equal :ready, matched.outcome

    # no_match -> proved non-applicability -> SKIP, rule not invoked
    skipped = Engine.evaluate(
      issue(labels: ["type:feature"]),
      readiness_policy([entry(when_condition: { "label" => "type:bug" })]),
      builtin_evaluators: table
    )
    assert_equal 1, calls.length, "rule must not run when applicability is definitely false"
    assert_equal :not_applicable, skipped.rules.first.applicability
    assert_equal :skip, skipped.rules.first.result
    assert_equal "not_applicable", skipped.rules.first.reason_code
    assert_equal :unknown, skipped.outcome, "zero applicable rules without opt-in is UNKNOWN"

    # unobserved labels -> applicability UNKNOWN, never SKIP, rule not invoked
    unknown = Engine.evaluate(
      issue(labels: nil),
      readiness_policy([entry(when_condition: { "label" => "type:bug" })]),
      builtin_evaluators: table
    )
    assert_equal 1, calls.length, "rule must not run when applicability is unknown"
    assert_equal :unknown, unknown.rules.first.applicability
    assert_equal :unknown, unknown.rules.first.result
    assert_equal "applicability_unknown", unknown.rules.first.reason_code
    refute_equal :skip, unknown.rules.first.result
    assert_equal :unknown, unknown.outcome

    # nil `when` applies to every issue in scope
    unconditional = Engine.evaluate(
      issue(labels: nil), readiness_policy([entry]),
      builtin_evaluators: table
    )
    assert_equal 2, calls.length
    assert_equal :applicable, unconditional.rules.first.applicability
    assert_equal :ready, unconditional.outcome
  end

  def test_applicability_unknown_combines_with_siblings
    passing = ->(_issue, _params, _facts) { RuleResult.new(result: :pass, reason_code: "ok", evidence: nil) }
    failing = ->(_issue, _params, _facts) { RuleResult.new(result: :fail, reason_code: "missing", evidence: nil) }
    undecided = entry(type: "builtin/required_section", when_condition: { "label" => "type:bug" })
    sibling = entry(type: "builtin/required_label", params: { "label" => "x" })

    with_pass = Engine.evaluate(
      issue(labels: nil),
      readiness_policy([undecided, sibling]),
      builtin_evaluators: { "builtin/required_section" => passing, "builtin/required_label" => passing }
    )
    assert_equal :unknown, with_pass.outcome

    with_fail = Engine.evaluate(
      issue(labels: nil),
      readiness_policy([undecided, sibling]),
      builtin_evaluators: { "builtin/required_section" => passing, "builtin/required_label" => failing }
    )
    assert_equal :not_ready, with_fail.outcome, "a definite FAIL outranks an UNKNOWN applicability"
  end

  # --- empty readiness ----------------------------------------------------

  def test_zero_applicable_rules_requires_allow_empty
    non_applicable = entry(when_condition: { "label" => "type:bug" })
    target = issue(labels: ["type:feature"])

    without = Engine.evaluate(target, readiness_policy([non_applicable], allow_empty: false))
    assert_equal :unknown, without.outcome
    assert_equal false, without.empty_readiness_opt_in
    assert_equal :skip, without.rules.first.result

    with = Engine.evaluate(target, readiness_policy([non_applicable], allow_empty: true))
    assert_equal :ready, with.outcome
    assert_equal true, with.empty_readiness_opt_in

    # An empty rule list is legal only through the same opt-in; the
    # engine still fails closed if such a policy reaches it.
    empty_closed = Engine.evaluate(target, readiness_policy([], allow_empty: false))
    assert_equal :unknown, empty_closed.outcome
    assert_empty empty_closed.rules
    assert_equal false, empty_closed.empty_readiness_opt_in

    empty_open = Engine.evaluate(target, readiness_policy([], allow_empty: true))
    assert_equal :ready, empty_open.outcome
    assert_equal true, empty_open.empty_readiness_opt_in
  end

  # --- built-in rule evaluation ------------------------------------------

  def test_unregistered_or_failing_rule_is_unknown
    target = issue

    # Unknown built-in id / version mismatch: fail closed even if a
    # policy object reached the engine without loader validation.
    unknown_id = Engine.evaluate(target, readiness_policy([entry(type: "builtin/not_a_rule")]))
    assert_equal :unknown, unknown_id.outcome
    assert_equal "unregistered_rule", unknown_id.rules.first.reason_code

    bad_version = Engine.evaluate(target, readiness_policy([entry(version: 2)]))
    assert_equal :unknown, bad_version.outcome
    assert_equal "unregistered_rule", bad_version.rules.first.reason_code

    # An absent evaluator in the injected table is rule_unavailable,
    # never PASS.
    missing = Engine.evaluate(target, readiness_policy([entry]), builtin_evaluators: {})
    assert_equal :unknown, missing.outcome
    assert_equal "rule_unavailable", missing.rules.first.reason_code
    assert_equal :applicable, missing.rules.first.applicability
    assert_equal :unknown, missing.rules.first.result

    # Rule exception -> UNKNOWN with the exception class as evidence.
    raising = { "builtin/required_section" => ->(_i, _p, _f) { raise ArgumentError, "bad" } }
    raised = Engine.evaluate(target, readiness_policy([entry]), builtin_evaluators: raising)
    assert_equal :unknown, raised.outcome
    assert_equal "rule_exception", raised.rules.first.reason_code
    assert_equal({ "exception" => "ArgumentError" }, raised.rules.first.evidence)

    # Malformed results are rejected: wrong type, unknown result value,
    # bad reason code, oversized or non-flat evidence.
    malformed_returns = [
      :pass,
      { result: :pass, reason_code: "ok", evidence: nil },
      RuleResult.new(result: :bogus, reason_code: "ok", evidence: nil),
      RuleResult.new(result: :pass, reason_code: "", evidence: nil),
      RuleResult.new(result: :pass, reason_code: "bad\ncode", evidence: nil),
      RuleResult.new(result: :pass, reason_code: "ok", evidence: { "nested" => { "a" => 1 } }),
      RuleResult.new(result: :pass, reason_code: "ok", evidence: (1..17).to_h { |i| ["k#{i}", i] })
    ]
    malformed_returns.each_with_index do |returned, index|
      table = { "builtin/required_section" => ->(_i, _p, _f) { returned } }
      result = Engine.evaluate(target, readiness_policy([entry]), builtin_evaluators: table)
      assert_equal :unknown, result.outcome, "malformed return #{index} must be UNKNOWN"
      assert_equal "malformed_rule_result", result.rules.first.reason_code, "malformed return #{index}"
    end

    # Valid FAIL -> NOT_READY; valid SKIP on an applicable rule -> UNKNOWN.
    failing = { "builtin/required_section" => ->(_i, _p, _f) { RuleResult.new(result: :fail, reason_code: "section_missing", evidence: { "section" => "Acceptance Criteria" }) } }
    not_ready = Engine.evaluate(target, readiness_policy([entry]), builtin_evaluators: failing)
    assert_equal :not_ready, not_ready.outcome
    assert_equal :fail, not_ready.rules.first.result
    assert_equal "section_missing", not_ready.rules.first.reason_code

    skipping = { "builtin/required_section" => ->(_i, _p, _f) { RuleResult.new(result: :skip, reason_code: "not_applicable", evidence: nil) } }
    skipped = Engine.evaluate(target, readiness_policy([entry], allow_empty: true), builtin_evaluators: skipping)
    assert_equal :unknown, skipped.outcome, "an applicable rule returning SKIP leaves no established check"
  end

  def test_custom_rule_requires_registration_and_declared_inputs
    target = issue
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    registration = custom_rule(inputs: ["approvals"])
    host = StubHost.new { |request| Observation.new(response: response_for(request), external: nil) }

    unregistered = Engine.evaluate(target, readiness_policy([rule]), custom_rules: [], rule_host: host)
    assert_equal :unknown, unregistered.outcome
    assert_equal "unregistered_rule", unregistered.rules.first.reason_code
    assert_empty host.requests

    wrong_version = Engine.evaluate(target, readiness_policy([rule]), custom_rules: [custom_rule(version: 2)], rule_host: host)
    assert_equal "unregistered_rule", wrong_version.rules.first.reason_code
    assert_empty host.requests

    missing = Engine.evaluate(target, readiness_policy([rule]), custom_rules: [registration], facts: {}, rule_host: host)
    assert_equal :unknown, missing.outcome
    assert_equal "missing_input", missing.rules.first.reason_code
    assert_equal({ "missing_inputs" => ["approvals"], "missing_input_total" => 1 }, missing.rules.first.evidence)
    assert_empty host.requests

    nil_value = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: { "approvals" => nil }, rule_host: host
    )
    assert_equal "missing_input", nil_value.rules.first.reason_code
    assert_empty host.requests

    no_host = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: { "approvals" => ["alice"] }, rule_host: nil
    )
    assert_equal :unknown, no_host.outcome
    assert_equal "rule_host_unavailable", no_host.rules.first.reason_code
  end

  def test_custom_rule_request_carries_only_declared_inputs
    target = issue
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    registration = custom_rule(inputs: ["approvals"])
    host = StubHost.new { |request| Observation.new(response: response_for(request), external: nil) }
    injected_facts = {
      "approvals" => ["alice", "bob"],
      "token" => "ghp_secret_value",
      "unrelated_issue" => "I_other"
    }

    assessment = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: injected_facts, rule_host: host
    )

    assert_equal :ready, assessment.outcome
    assert_equal 1, host.requests.length
    request = host.requests.first
    assert_predicate request, :frozen?
    assert_equal({ "approvals" => ["alice", "bob"] }, request["facts"])
    refute request["facts"].key?("token")
    refute request["facts"].key?("unrelated_issue")
    assert_equal "dan.rule/v1", request["schema"]
    assert_equal "request", request["message"]
    assert_equal({ "id" => "custom/design-approved", "version" => 1 }, request["rule"])
    assert_equal({ "artifact" => "design.md" }, request["config"])
    assert_equal target.to_h, request["issue"]
    assert_empty Dan::Schema.check_ref("dan.rule/v1#/$defs/request", request)
    serialized = Dan::Schema::CanonicalJson.emit(request)
    refute_includes serialized, "ghp_secret_value"
    refute_includes serialized, "I_other"

    # Injected caller data is copied, never frozen or mutated.
    refute_predicate injected_facts, :frozen?
    refute_predicate injected_facts["approvals"], :frozen?

    # Deterministic request id: same inputs -> same id; changed facts -> new id.
    second = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: injected_facts, rule_host: host
    )
    assert_equal request["request_id"], host.requests.last["request_id"]
    assert_equal assessment, second

    changed = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: { "approvals" => ["mallory"] }, rule_host: host
    )
    refute_equal request["request_id"], host.requests.last["request_id"]
    assert_equal :ready, changed.outcome
  end

  def test_malformed_rule_request_is_unknown
    target = issue
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    registration = custom_rule(inputs: ["approvals"])
    host = StubHost.new { |request| Observation.new(response: response_for(request), external: nil) }

    # A declared fact that cannot appear in bounded JSON makes the request invalid.
    result = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: { "approvals" => [Object.new] }, rule_host: host
    )
    assert_equal :unknown, result.outcome
    assert_equal "malformed_rule_request", result.rules.first.reason_code
    assert_empty host.requests
  end

  def test_malformed_or_misaddressed_observation_is_unknown
    target = issue
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    registration = custom_rule(inputs: ["approvals"])
    facts = { "approvals" => ["alice"] }

    evaluate_with = lambda do |host|
      Engine.evaluate(
        target, readiness_policy([rule]), custom_rules: [registration],
        facts: facts, rule_host: host
      )
    end

    # Valid PASS observation.
    passing = evaluate_with.call(StubHost.new { |req| Observation.new(response: response_for(req), external: nil) })
    assert_equal :ready, passing.outcome
    assert_equal :pass, passing.rules.first.result
    assert_equal "ok", passing.rules.first.reason_code
    assert_nil passing.rules.first.external

    # Valid FAIL observation.
    failing = evaluate_with.call(StubHost.new { |req| Observation.new(response: response_for(req, result: "FAIL", reason_code: "not_approved"), external: nil) })
    assert_equal :not_ready, failing.outcome
    assert_equal :fail, failing.rules.first.result

    # Valid UNKNOWN and SKIP observations stay in the closed algebra.
    unknown = evaluate_with.call(StubHost.new { |req| Observation.new(response: response_for(req, result: "UNKNOWN", reason_code: "host_unknown"), external: nil) })
    assert_equal :unknown, unknown.outcome
    assert_equal :unknown, unknown.rules.first.result

    skip = evaluate_with.call(StubHost.new { |req| Observation.new(response: response_for(req, result: "SKIP", reason_code: "not_applicable"), external: nil) })
    assert_equal :unknown, skip.outcome

    cyclic = {}
    cyclic["self"] = cyclic
    cases = {
      "malformed_rule_result" => [
        ->(_req) { Observation.new(response: "PASS", external: nil) },
        ->(_req) { Observation.new(response: { "schema" => "dan.rule/v1" }, external: nil) },
        ->(req) { Observation.new(response: response_for(req).merge("extra" => 1), external: nil) },
        ->(req) { Observation.new(response: response_for(req).merge("result" => "MAYBE"), external: nil) },
        ->(req) { Observation.new(response: response_for(req).merge("evidence" => { "nested" => { "a" => 1 } }), external: nil) },
        ->(req) { Observation.new(response: response_for(req).merge("reason_code" => false), external: nil) },
        ->(req) { Observation.new(response: response_for(req).merge("evidence" => false), external: nil) },
        ->(_req) { Observation.new(response: cyclic, external: nil) },
        ->(_req) { Observation.new(response: { :sym => 1 }, external: nil) },
        ->(_req) { { "schema" => "dan.rule/v1" } },
        ->(_req) { nil },
        ->(_req) { "not an observation" }
      ],
      "rule_observation_missing" => [
        ->(_req) { Observation.new(response: nil, external: nil) }
      ],
      "rule_identity_mismatch" => [
        ->(req) { Observation.new(response: response_for(req).merge("request_id" => "req-other"), external: nil) },
        ->(req) { Observation.new(response: response_for(req).merge("rule" => { "id" => "custom/other", "version" => 1 }), external: nil) },
        ->(req) { Observation.new(response: response_for(req).merge("rule" => { "id" => "custom/design-approved", "version" => 2 }), external: nil) }
      ],
      "malformed_rule_metadata" => [
        ->(req) { Observation.new(response: response_for(req), external: { "executable" => { "id" => "host", "version" => 1 } }) },
        ->(req) { Observation.new(response: response_for(req), external: cyclic) }
      ],
      "rule_exception" => [
        ->(_req) { raise "host exploded" }
      ]
    }

    cases.each do |expected_reason, builders|
      builders.each_with_index do |builder, index|
        host = StubHost.new { |req| builder.call(req) }
        assessment = evaluate_with.call(host)
        outcome = assessment.rules.first
        assert_equal :unknown, assessment.outcome, "#{expected_reason} case #{index} must be UNKNOWN"
        assert_equal :unknown, outcome.result, "#{expected_reason} case #{index}"
        assert_equal expected_reason, outcome.reason_code, "#{expected_reason} case #{index}"
      end
    end

    raising = evaluate_with.call(RaisingHost.new)
    assert_equal :unknown, raising.outcome
    assert_equal "rule_exception", raising.rules.first.reason_code
    assert_equal({ "exception" => "RuntimeError" }, raising.rules.first.evidence)

    # Valid external metadata is retained and frozen.
    recorded = nil
    hosted = evaluate_with.call(StubHost.new do |req|
      recorded = {
        "executable" => { "id" => "host", "version" => 1 },
        "argv_digest" => "b" * 64,
        "input_digest" => "c" * 64,
        "response" => response_for(req),
        "observation" => { "duration_ms" => 12 }
      }
      Observation.new(response: response_for(req), external: recorded)
    end)
    assert_equal :ready, hosted.outcome
    assert_equal recorded, hosted.rules.first.external
    assert_predicate hosted.rules.first.external, :frozen?
    assert_empty Dan::Schema.check_ref("dan.selection-record/v1#/$defs/externalExecution", hosted.rules.first.external)
  end

  def test_request_id_binds_full_issue_projection
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    registration = custom_rule(inputs: ["approvals"])
    facts = { "approvals" => ["alice"] }

    request_id_for = lambda do |target|
      host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
      Engine.evaluate(
        target, readiness_policy([rule]), custom_rules: [registration],
        facts: facts, rule_host: host
      )
      host.requests.first["request_id"]
    end

    # Deterministic: identical request content carries an identical id.
    assert_equal request_id_for.call(issue), request_id_for.call(issue)

    # Any difference in the sent issue projection changes the request id;
    # the response binding covers the whole projection, not only
    # identity + revision + content_digest.
    base = request_id_for.call(issue)
    variants = {
      "labels" => issue(labels: ["type:feature"]),
      "milestone" => issue(milestone: "v0.6"),
      "title" => issue(title: "t2"),
      "issue_id" => issue(issue_id: "I_kwDO_2")
    }
    variants.each do |field, variant|
      refute_equal base, request_id_for.call(variant), "#{field} change must change request_id"
    end
  end

  def test_falsy_external_metadata_is_unknown
    target = issue
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    registration = custom_rule(inputs: ["approvals"])
    facts = { "approvals" => ["alice"] }

    # A falsy non-nil external bypasses nothing: only nil means absent,
    # anything else must validate as externalExecution or the whole
    # observation is UNKNOWN.
    [false, "not-metadata", ["a"], 0].each do |external|
      host = StubHost.new { |req| Observation.new(response: response_for(req), external: external) }
      assessment = Engine.evaluate(
        target, readiness_policy([rule]), custom_rules: [registration],
        facts: facts, rule_host: host
      )
      outcome = assessment.rules.first
      assert_equal :unknown, assessment.outcome, "external=#{external.inspect} must be UNKNOWN"
      assert_equal "malformed_rule_metadata", outcome.reason_code, "external=#{external.inspect}"
      assert_nil outcome.external
    end
  end

  def test_external_metadata_is_bounded_before_validation
    target = issue
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    registration = custom_rule(inputs: ["approvals"])
    facts = { "approvals" => ["alice"] }
    evaluate_with = lambda do |host|
      Engine.evaluate(
        target, readiness_policy([rule]), custom_rules: [registration],
        facts: facts, rule_host: host
      )
    end

    external_for = lambda do |req|
      {
        "executable" => { "id" => "host", "version" => 1 },
        "argv_digest" => "b" * 64,
        "input_digest" => "c" * 64,
        "response" => response_for(req),
        "observation" => { "duration_ms" => 12 }
      }
    end

    # An external larger than the declared response bound is rejected at
    # bound cost — the host cannot force full schema validation on an
    # arbitrarily large payload (the same guarantee the response path
    # gets from its upfront bounded_size measurement).
    outcome = evaluate_with.call(
      StubHost.new do |req|
        oversized = external_for.call(req).merge("observation" => { "blob" => "x" * 70_000 })
        Observation.new(response: response_for(req), external: oversized)
      end
    ).rules.first
    assert_equal :unknown, outcome.result
    assert_equal "metadata_too_large", outcome.reason_code
    assert_nil outcome.external

    # An over-deep external is malformed metadata, matching the
    # response path's :too_deep handling.
    outcome = evaluate_with.call(
      StubHost.new do |req|
        deep = external_for.call(req)
        (Dan::Schema::Validator::MAX_DEPTH + 2).times do
          deep["observation"] = { "n" => deep["observation"] }
        end
        Observation.new(response: response_for(req), external: deep)
      end
    ).rules.first
    assert_equal :unknown, outcome.result
    assert_equal "malformed_rule_metadata", outcome.reason_code

    # An unserializable (non-JSON) external is malformed metadata too.
    outcome = evaluate_with.call(
      StubHost.new { |req| Observation.new(response: response_for(req), external: { :sym => 1 }) }
    ).rules.first
    assert_equal :unknown, outcome.result
    assert_equal "malformed_rule_metadata", outcome.reason_code

    # A "response" member carrying a deeply nested key is rejected at
    # bound cost as well — the bound is measured before the echo
    # comparison, so ==/schema work only ever runs on a bound-checked
    # structure.
    outcome = evaluate_with.call(
      StubHost.new do |req|
        deep_key = "x"
        50_000.times { deep_key = [deep_key] }
        forged = {}.compare_by_identity
        forged[deep_key] = 1
        response_for(req).keys[1..].each { |key| forged[key] = 1 }
        forged_external = external_for.call(req).merge("response" => forged)
        Observation.new(response: response_for(req), external: forged_external)
      end
    ).rules.first
    assert_equal :unknown, outcome.result
    assert_equal "malformed_rule_metadata", outcome.reason_code

    # A conforming external within the bound is still recorded.
    recorded = nil
    hosted = evaluate_with.call(
      StubHost.new do |req|
        recorded = external_for.call(req)
        Observation.new(response: response_for(req), external: recorded)
      end
    )
    assert_equal :ready, hosted.outcome
    assert_equal recorded, hosted.rules.first.external
  end

  # The external's depth bound is measured from the external's own root:
  # a member nested so its leaf sits exactly at MAX_DEPTH is accepted,
  # one level deeper is malformed metadata. The embedded "response"
  # member is necessarily shallow anyway (dan.rule/v1 members are
  # strings, scalars, and flat evidence — a schema-valid response can
  # never reach the depth boundary at all), so the deep "observation"
  # member is what actually exercises the boundary.
  def test_external_depth_bound_is_measured_from_external_root
    target = issue
    rule = entry(type: "custom/design-approved", version: 1)
    registration = custom_rule(inputs: ["approvals"])
    facts = { "approvals" => ["alice"] }
    evaluate_with = lambda do |wraps|
      host = StubHost.new do |req|
        obs = "leaf"
        wraps.times { obs = { "n" => obs } }
        Observation.new(
          response: response_for(req),
          external: {
            "executable" => { "id" => "host", "version" => 1 },
            "argv_digest" => "b" * 64,
            "input_digest" => "c" * 64,
            "response" => response_for(req),
            "observation" => obs
          }
        )
      end
      Engine.evaluate(
        target, readiness_policy([rule]), custom_rules: [registration],
        facts: facts, rule_host: host
      )
    end

    # leaf at depth 1 + wraps: MAX_DEPTH - 1 wraps puts it exactly at
    # the bound; MAX_DEPTH wraps pushes it one level over.
    assert_equal :ready, evaluate_with.call(Dan::Schema::Validator::MAX_DEPTH - 1).outcome

    over = evaluate_with.call(Dan::Schema::Validator::MAX_DEPTH).rules.first
    assert_equal :unknown, over.result
    assert_equal "malformed_rule_metadata", over.reason_code
  end

  # The external object embeds the validated response for the selection
  # record (the same echo contract as request_id/rule): response bytes
  # are bounded once, so a response that fits the declared cap is not
  # rejected just because the wrapper carrying it (plus its metadata)
  # is larger than the cap. The echo is verified — a response member
  # that differs from the validated response is malformed metadata —
  # and the metadata itself is still bounded by the same limit.
  def test_external_response_member_does_not_consume_the_response_cap
    target = issue
    rule = entry(type: "custom/design-approved", version: 1)
    registration = custom_rule(inputs: ["approvals"], max_response_bytes: 600)
    facts = { "approvals" => ["alice"] }
    external_for = lambda do |req, observation:|
      {
        "executable" => { "id" => "host", "version" => 1 },
        "argv_digest" => "b" * 64,
        "input_digest" => "c" * 64,
        "response" => response_for(req),
        "observation" => observation
      }
    end
    evaluate_with = lambda do |builder|
      host = StubHost.new do |req|
        Observation.new(response: response_for(req), external: builder.call(req))
      end
      Engine.evaluate(
        target, readiness_policy([rule]), custom_rules: [registration],
        facts: facts, rule_host: host
      )
    end

    # external exceeds the 600-byte cap only because it carries the
    # already-bounded response — recorded, not metadata_too_large.
    recorded = nil
    assessment = evaluate_with.call(lambda do |req|
      recorded = external_for.call(req, observation: { "duration_ms" => 12, "note" => "n" * 150 })
    end)
    assert_equal :ready, assessment.outcome
    assert_equal recorded, assessment.rules.first.external

    # A response member that does not echo the validated response is
    # malformed metadata — the metadata bound cannot be stretched by a
    # substituted or oversized embedded response.
    assessment = evaluate_with.call(lambda do |req|
      external_for.call(req, observation: { "duration_ms" => 12 })
        .merge("response" => { "result" => "PASS" })
    end)
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_metadata", assessment.rules.first.reason_code

    # Metadata beyond the response cap is still rejected.
    assessment = evaluate_with.call(lambda do |req|
      external_for.call(req, observation: { "blob" => "x" * 2000 })
    end)
    assert_equal :unknown, assessment.outcome
    assert_equal "metadata_too_large", assessment.rules.first.reason_code
  end

  # The external response echo is exact, not Ruby-==: a member recorded
  # with a different JSON numeric type (1.0 where the validated response
  # held 1) is not an echo of what was validated — replay metadata would
  # otherwise misrepresent the response.
  def test_external_response_echo_is_type_strict
    target = issue
    rule = entry(type: "custom/design-approved", version: 1)
    registration = custom_rule(inputs: ["approvals"])
    facts = { "approvals" => ["alice"] }

    host = StubHost.new do |req|
      response = response_for(req, evidence: { "count" => 1 })
      external = {
        "executable" => { "id" => "host", "version" => 1 },
        "argv_digest" => "b" * 64,
        "input_digest" => "c" * 64,
        "response" => response.merge("evidence" => { "count" => 1.0 }),
        "observation" => {}
      }
      Observation.new(response: response, external: external)
    end
    outcome = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: facts, rule_host: host
    ).rules.first
    assert_equal :unknown, outcome.result
    assert_equal "malformed_rule_metadata", outcome.reason_code

    # An echo identical down to numeric types is still recorded.
    recorded = nil
    assessment = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: facts,
      rule_host: StubHost.new do |req|
        recorded = {
          "executable" => { "id" => "host", "version" => 1 },
          "argv_digest" => "b" * 64,
          "input_digest" => "c" * 64,
          "response" => response_for(req, evidence: { "count" => 1 }),
          "observation" => {}
        }
        Observation.new(response: response_for(req, evidence: { "count" => 1 }), external: recorded)
      end
    )
    assert_equal :ready, assessment.outcome
    assert_equal recorded, assessment.rules.first.external
  end

  def test_outcome_config_is_copied_and_frozen
    target = issue
    params = { "artifact" => "design.md", "window" => { "days" => 7 } }
    rule = entry(type: "custom/design-approved", version: 1, params: params)
    registration = custom_rule(inputs: ["approvals"])
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }

    assessment = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: { "approvals" => ["alice"] }, rule_host: host
    )

    config = assessment.rules.first.config
    assert_equal params, config
    refute_same params, config
    assert_predicate config, :frozen?
    assert_predicate config["window"], :frozen?

    # Later caller mutation of the injected entry params cannot rewrite
    # the recorded config.
    params["artifact"] = "other.md"
    params["window"]["days"] = 0
    assert_equal({ "artifact" => "design.md", "window" => { "days" => 7 } }, config)
  end

  def test_unbounded_injected_structure_is_unknown
    target = issue
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    registration = custom_rule(inputs: ["approvals"])
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }

    evaluate = lambda do |facts:, rule_entry: rule|
      Engine.evaluate(
        target, readiness_policy([rule_entry]), custom_rules: [registration],
        facts: facts, rule_host: host
      )
    end

    # Cyclic injected fact: bounded before any recursive walk, so it is
    # recorded UNKNOWN instead of escaping as SystemStackError.
    cyclic = {}
    cyclic["self"] = cyclic
    assessment = evaluate.call(facts: { "approvals" => cyclic })
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_request", assessment.rules.first.reason_code
    assert_empty host.requests

    # Nesting past the system's data bound is UNKNOWN, not a stack fault.
    deep = "x"
    40.times { deep = [deep] }
    assessment = evaluate.call(facts: { "approvals" => deep })
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_request", assessment.rules.first.reason_code

    # A shared (DAG, acyclic) reference is not a cycle and stays valid.
    shared = { "v" => 1 }
    assessment = evaluate.call(facts: { "approvals" => [shared, shared] })
    assert_equal :ready, assessment.outcome

    # Cyclic rule params make the rule config malformed, not a crash.
    cyclic_params = {}
    cyclic_params["self"] = cyclic_params
    bad = entry(type: "custom/design-approved", version: 1, params: cyclic_params)
    assessment = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad)
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_config", assessment.rules.first.reason_code

    # Cyclic `when` is bounded before condition evaluation recurses.
    cyclic_when = {}
    cyclic_when["all"] = [cyclic_when]
    bad = entry(type: "custom/design-approved", version: 1, params: { "a" => 1 }, when_condition: cyclic_when)
    assessment = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad)
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_config", assessment.rules.first.reason_code

    # Cyclic or over-deep rule version is bounded the same way: it flows
    # into the frozen request, so it must not reach deep_freeze/digest.
    cyclic_version = {}
    cyclic_version["self"] = cyclic_version
    bad = entry(type: "custom/design-approved", version: cyclic_version, params: { "a" => 1 })
    assessment = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad)
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_config", assessment.rules.first.reason_code

    deep_version = "v"
    40.times { deep_version = [deep_version] }
    bad = entry(type: "custom/design-approved", version: deep_version, params: { "a" => 1 })
    assessment = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad)
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_config", assessment.rules.first.reason_code

    # A non-String rule type can never address a rule and must not reach
    # the type dispatch (start_with?) at all.
    bad = entry(type: :design, version: 1, params: {})
    assessment = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad)
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_config", assessment.rules.first.reason_code

    # A `when` condition that does not satisfy the condition schema is
    # malformed config: it must be rejected before Condition.evaluate,
    # not crash inside fold or silently match on a malformed leaf.
    [
      { "all" => nil },
      { "all" => ["not a condition"] },
      { "not" => "x" },
      { "label" => "type:bug", "extra" => 1 }
    ].each do |when_node|
      bad = entry(type: "custom/design-approved", version: 1, params: { "a" => 1 }, when_condition: when_node)
      assessment = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad)
      assert_equal :unknown, assessment.outcome, "when #{when_node.inspect}"
      assert_equal "malformed_rule_config", assessment.rules.first.reason_code, "when #{when_node.inspect}"
    end

    # Entry fields are validated against the frozen ruleEntry contract:
    # a non-integer or out-of-range version (including Float equality
    # against the registration check), a type outside the id pattern
    # and params beyond the declared bounds are malformed config and
    # can never leak into the recorded outcome.
    [
      entry(type: "custom/design-approved", version: +"1", params: { "a" => 1 }),
      entry(type: "custom/design-approved", version: 1.0, params: { "a" => 1 }),
      entry(type: "custom/design-approved", version: 0, params: { "a" => 1 }),
      entry(type: "bogus", version: 1, params: { "a" => 1 }),
      entry(type: "custom/design-approved", version: 1, params: (1..33).to_h { |i| ["k#{i}", i] }),
      entry(type: "custom/design-approved", version: 1, params: { "blob" => "x" * 9000 })
    ].each do |bad|
      assessment = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad)
      assert_equal :unknown, assessment.outcome, "entry #{bad.inspect}"
      assert_equal "malformed_rule_config", assessment.rules.first.reason_code, "entry #{bad.inspect}"
    end

    # The malformed fallback still records a conforming ruleEvaluation:
    # a type or version rejected by ruleEntry is only echoed back when
    # it itself fits the record's id/version contract.
    {
      entry(type: "bad\n", version: 1, params: {}) => "unknown",
      entry(type: "x" * 600, version: 1, params: {}) => "unknown",
      entry(type: "bogus", version: 1, params: {}) => "bogus"
    }.each do |bad, recorded_id|
      outcome = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad).rules.first
      assert_equal "malformed_rule_config", outcome.reason_code
      assert_equal recorded_id, outcome.rule_id
    end
    [-1, 0, 2**33].each do |v|
      outcome = evaluate.call(
        facts: { "approvals" => ["a"] },
        rule_entry: entry(type: "custom/design-approved", version: v, params: {})
      ).rules.first
      assert_equal "malformed_rule_config", outcome.reason_code
      assert_equal 1, outcome.rule_version
    end

    # A fact near the system's data bound stays malformed even though
    # it nests two levels deeper inside the assembled request: depth
    # overflow is malformed, not a byte-limit rejection.
    near = "x"
    (Dan::Schema::Validator::MAX_DEPTH - 1).times { near = [near] }
    sent = host.requests.length
    assessment = evaluate.call(facts: { "approvals" => near })
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_request", assessment.rules.first.reason_code
    assert_equal sent, host.requests.length

    # The builtin path bounds injected facts before the evaluator runs:
    # a cyclic fact makes the evaluation UNKNOWN and the evaluator is
    # never invoked.
    called = false
    evaluator = ->(_issue, _params, _facts) { called = true; RuleResult.new(result: :pass, reason_code: "ok", evidence: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([entry(type: "builtin/required_section")]),
      facts: { "approvals" => cyclic }, builtin_evaluators: { "builtin/required_section" => evaluator }
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_request", assessment.rules.first.reason_code
    refute called

    # A shared-reference DAG of facts expands under canonical
    # measurement, so the boundedJson gate rejects it before the copy
    # can amplify it — for both builtin and custom paths.
    dag = "x"
    24.times { dag = [dag, dag] }
    called = false
    assessment = Engine.evaluate(
      target, readiness_policy([entry(type: "builtin/required_section")]),
      facts: { "a" => dag }, builtin_evaluators: { "builtin/required_section" => evaluator }
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_request", assessment.rules.first.reason_code
    refute called

    dag_rule = entry(type: "custom/design-approved", version: 1, params: { "a" => 1 })
    assessment = evaluate.call(facts: { "approvals" => dag }, rule_entry: dag_rule)
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_request", assessment.rules.first.reason_code

    # A shared-reference `when` DAG is bounded by canonical size before
    # schema validation or the copy can expand it.
    dag_when = { "label" => "type:bug" }
    20.times { dag_when = { "all" => [dag_when, dag_when] } }
    bad = entry(type: "custom/design-approved", version: 1, params: { "a" => 1 }, when_condition: dag_when)
    assessment = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad)
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_config", assessment.rules.first.reason_code

    # The `when` bound is exact: canonical size at CONDITION_MAX_BYTES
    # is accepted, past it is malformed_rule_config. (Leaves share one
    # object — shared references are legal; only the canonical size is
    # bounded.)
    leaf = { "label" => "x" * 100 }
    inner = { "all" => [leaf] * 32 }
    under = { "all" => [inner] * 4 }
    under_size = Dan::Schema::CanonicalJson.bounded_size(under, 1 << 20, Dan::Schema::Validator::MAX_DEPTH)
    assert_operator under_size, :<=, Dan::Readiness::Engine::CONDITION_MAX_BYTES
    bad = entry(type: "custom/design-approved", version: 1, params: { "a" => 1 }, when_condition: under)
    assessment = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad)
    refute_equal "malformed_rule_config", assessment.rules.first.reason_code

    over = { "all" => [inner] * 5 }
    over_size = Dan::Schema::CanonicalJson.bounded_size(over, 1 << 20, Dan::Schema::Validator::MAX_DEPTH)
    assert_operator over_size, :>, Dan::Readiness::Engine::CONDITION_MAX_BYTES
    bad = entry(type: "custom/design-approved", version: 1, params: { "a" => 1 }, when_condition: over)
    assessment = evaluate.call(facts: { "approvals" => ["a"] }, rule_entry: bad)
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_config", assessment.rules.first.reason_code

    # A non-Hash facts argument cannot even be keyed: it is malformed
    # input for every rule path, not a crash.
    assessment = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: "not a hash", rule_host: host
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_request", assessment.rules.first.reason_code

    called = false
    assessment = Engine.evaluate(
      target, readiness_policy([entry(type: "builtin/required_section")]),
      facts: "not a hash", builtin_evaluators: { "builtin/required_section" => evaluator }
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "malformed_rule_request", assessment.rules.first.reason_code
    refute called
  end

  def test_params_must_fit_the_recorded_config_contract
    target = issue
    registration = custom_rule(inputs: ["approvals"])
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }

    # ruleEntry bounds params' size and property count but not their
    # shape; ruleEvaluation.config requires boundedJson — bounded
    # scalars and containers. Params legal under ruleEntry but illegal
    # under boundedJson are malformed config, never recorded evidence.
    {
      "oversize scalar string" => { "section" => "x" * 8000 },
      "over-wide array" => { "a" => [1] * 257 },
      "over-wide nested object" => { "a" => (1..300).to_h { |i| ["k#{i}", i] } },
      "non-JSON value" => { "a" => Object.new },
      "control-char string" => { "a" => "bad\u0007string" }
    }.each do |label, params|
      [
        entry(type: "builtin/required_section", version: 1, params: params),
        entry(type: "custom/design-approved", version: 1, params: params)
      ].each do |bad|
        assessment = Engine.evaluate(
          target, readiness_policy([bad]), custom_rules: [registration],
          facts: { "approvals" => ["a"] }, rule_host: host
        )
        outcome = assessment.rules.first
        assert_equal :unknown, assessment.outcome, "#{label} #{bad.type}"
        assert_equal "malformed_rule_config", outcome.reason_code, "#{label} #{bad.type}"
        assert_empty Dan::Schema.check_ref(
          "dan.selection-record/v1#/$defs/ruleEvaluation", record_wire(outcome)
        ), "#{label} #{bad.type}"
      end
    end
    assert_empty host.requests

    # Params at the boundedJson scalar/array bounds are still legal
    # config: a builtin entry reaches the empty injected evaluator table
    # and a custom entry reaches the host.
    builtin = entry(type: "builtin/required_section", version: 1, params: { "section" => "x" * 1024 })
    assessment = Engine.evaluate(target, readiness_policy([builtin]), builtin_evaluators: {})
    assert_equal "rule_unavailable", assessment.rules.first.reason_code

    custom = entry(
      type: "custom/design-approved", version: 1,
      params: { "artifact" => "x" * 1024, "list" => [1] * 256 }
    )
    assessment = Engine.evaluate(
      target, readiness_policy([custom]), custom_rules: [registration],
      facts: { "approvals" => ["a"] }, rule_host: host
    )
    assert_equal :ready, assessment.outcome
    assert_equal 1, host.requests.length
  end

  def test_builtin_params_contract_is_enforced
    target = issue
    called = []
    evaluator = ->(_i, params, _f) { called << params; RuleResult.new(result: :pass, reason_code: "ok", evidence: nil) }
    evaluators = {
      "builtin/required_section" => evaluator,
      "builtin/decisions_resolved" => evaluator,
      "builtin/checklist_resolved" => evaluator
    }
    evaluate = lambda do |rule_entry, table: evaluators, labels: ["type:bug"]|
      Engine.evaluate(
        issue(labels: labels), readiness_policy([rule_entry]),
        builtin_evaluators: table
      )
    end

    # The registry's required/optional/kind contract holds on the
    # injected path exactly as on the loader path: the evaluator only
    # ever sees contract-conforming params.
    {
      "missing required" => entry(type: "builtin/required_section", params: {}),
      "wrong-typed required" => entry(type: "builtin/required_section", params: { "section" => 5 }),
      "unknown param" => entry(type: "builtin/required_section", params: { "section" => "S", "bogus" => 1 }),
      "missing one of several required" => entry(
        type: "builtin/decisions_resolved",
        params: { "section" => "D", "allow_missing" => true }
      ),
      "wrong-typed boolean" => entry(
        type: "builtin/decisions_resolved",
        params: { "section" => "D", "allow_missing" => 1, "require_rationale" => true }
      ),
      "wrong-typed optional" => entry(type: "builtin/checklist_resolved", params: { "section" => 3 })
    }.each do |label, bad|
      outcome = evaluate.call(bad).rules.first
      assert_equal :unknown, outcome.result, label
      assert_equal "malformed_rule_config", outcome.reason_code, label
      assert_empty Dan::Schema.check_ref(
        "dan.selection-record/v1#/$defs/ruleEvaluation", record_wire(outcome)
      ), label
    end
    assert_empty called

    # Contract violations outrank evaluator availability.
    outcome = evaluate.call(
      entry(type: "builtin/required_section", params: {}), table: {}
    ).rules.first
    assert_equal "malformed_rule_config", outcome.reason_code

    # Registration outranks the param contract: an unregistered id is
    # unregistered_rule even with arbitrary params.
    outcome = evaluate.call(
      entry(type: "builtin/not_a_rule", params: { "anything" => 1 })
    ).rules.first
    assert_equal "unregistered_rule", outcome.reason_code

    # Applicability is still decided before the rule contract: a
    # non-applicable entry with bad params records SKIP, matching the
    # unregistered-rule ordering.
    outcome = evaluate.call(
      entry(type: "builtin/required_section", params: {}, when_condition: { "label" => "type:bug" }),
      labels: ["type:feature"]
    ).rules.first
    assert_equal :not_applicable, outcome.applicability
    assert_equal :skip, outcome.result

    # Contract-conforming params — required only, and required plus a
    # kind-correct optional — still reach the evaluator.
    ready = evaluate.call(entry(type: "builtin/required_section"))
    assert_equal :ready, ready.outcome
    ready = evaluate.call(entry(type: "builtin/checklist_resolved", params: { "section" => "S" }))
    assert_equal :ready, ready.outcome
    assert_equal 2, called.length
  end

  def test_evaluation_does_not_freeze_caller_entry
    target = issue
    type = +"custom/design-approved"
    version = +"1"
    params = { "artifact" => "design.md" }
    when_node = { "label" => "type:bug" }
    rule = entry(type: type, version: version, params: params, when_condition: when_node)
    registration = custom_rule(inputs: ["approvals"])
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }

    assessment = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: { "approvals" => ["alice"] }, rule_host: host
    )

    # The frozen request/outcome are built from copies; the caller's
    # injected strings and hashes stay mutable after evaluation.
    refute_predicate type, :frozen?
    refute_predicate version, :frozen?
    refute_predicate params, :frozen?
    refute_predicate when_node, :frozen?
    outcome = assessment.rules.first
    assert_equal "custom/design-approved", outcome.rule_id
    assert_predicate outcome.rule_id, :frozen?
    refute_same type, outcome.rule_id
  end

  def test_rule_byte_limits_are_enforced
    target = issue
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    facts = { "approvals" => ["alice"] }

    registration = lambda do |request_bytes:, response_bytes:|
      Dan::Policy::CustomRule.new(
        id: "custom/design-approved", version: 1,
        argv: ["/opt/rules/design-check", "--strict"],
        env_allowlist: ["RULES_HOME"], inputs: ["approvals"],
        limits: Dan::Policy::RuleLimits.new(
          max_request_bytes: request_bytes, max_response_bytes: response_bytes,
          max_wall_ms: 30_000, max_stderr_bytes: 8192
        )
      )
    end

    # A request over the declared bound never reaches the host.
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([rule]),
      custom_rules: [registration.call(request_bytes: 1, response_bytes: 65_536)],
      facts: facts, rule_host: host
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "request_too_large", assessment.rules.first.reason_code
    assert_empty host.requests

    # An oversized response is rejected before it is trusted.
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([rule]),
      custom_rules: [registration.call(request_bytes: 65_536, response_bytes: 1)],
      facts: facts, rule_host: host
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "response_too_large", assessment.rules.first.reason_code
    assert_equal 1, host.requests.length

    # A shallow but oversized injected fact is also rejected at bound
    # cost: the limit is measured before the digest/freeze/validate work
    # and the host is never called. (Individual fact values must satisfy
    # boundedJson — strings capped at 1024 chars — so the oversized
    # value is an array of contract-legal strings.)
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([rule]),
      custom_rules: [registration.call(request_bytes: 4096, response_bytes: 65_536)],
      facts: { "approvals" => ["a" * 1000] * 6 }, rule_host: host
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "request_too_large", assessment.rules.first.reason_code
    assert_empty host.requests

    # Limits at or above the actual sizes keep the rule running.
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([rule]),
      custom_rules: [registration.call(request_bytes: 65_536, response_bytes: 65_536)],
      facts: facts, rule_host: host
    )
    assert_equal :ready, assessment.outcome

    # The limit is measured on the placeholder-id request, whose width
    # must equal the emitted request exactly: the real emitted size is
    # the acceptance boundary — the real size passes and one byte below
    # it is rejected before the host is called.
    emitted = host.requests.last
    actual_bytes = Dan::Schema::CanonicalJson.bounded_size(emitted, 1 << 20, Dan::Schema::Validator::MAX_DEPTH)
    assert_kind_of Integer, actual_bytes

    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([rule]),
      custom_rules: [registration.call(request_bytes: actual_bytes, response_bytes: 65_536)],
      facts: facts, rule_host: host
    )
    assert_equal :ready, assessment.outcome
    assert_equal 1, host.requests.length

    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([rule]),
      custom_rules: [registration.call(request_bytes: actual_bytes - 1, response_bytes: 65_536)],
      facts: facts, rule_host: host
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "request_too_large", assessment.rules.first.reason_code
    assert_empty host.requests

    # Two inputs each under the limit but over it in aggregate are
    # rejected before the host is called. The cumulative budget also
    # caps per-input traversal at the remaining bytes, so the total
    # measurement/copy cost stays within the declared bound; the
    # observable rejection here flows through the assembled-request
    # check as well (the sums exceed the limit either way).
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([rule]),
      custom_rules: [Dan::Policy::CustomRule.new(
        id: "custom/design-approved", version: 1,
        argv: ["/opt/rules/design-check"], env_allowlist: [],
        inputs: ["a", "b"],
        limits: Dan::Policy::RuleLimits.new(
          max_request_bytes: 2048, max_response_bytes: 65_536,
          max_wall_ms: 30_000, max_stderr_bytes: 8192
        )
      )],
      facts: { "a" => "x" * 1000, "b" => "y" * 1000 }, rule_host: host
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "request_too_large", assessment.rules.first.reason_code
    assert_empty host.requests
  end

  def test_over_limit_request_never_copies_unchecked_components
    # max_request_bytes is a bound on the work spent building the
    # request, not only on the emitted bytes: every component (declared
    # facts, rule config, the issue projection) is measured against the
    # remaining budget by early-abort bounded_size before copy_value
    # runs, so an over-limit request never duplicates the caller's data.
    body = "x" * 100_000
    body.singleton_class.prepend(
      Module.new do
        def dup
          @dup_calls = (@dup_calls || 0) + 1
          super
        end
      end
    )
    target = issue(body: body)
    rule = entry(type: "custom/design-approved", version: 1, params: {})
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([rule]),
      custom_rules: [custom_rule(max_request_bytes: 4096)],
      facts: { "approvals" => ["a"] }, rule_host: host
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "request_too_large", assessment.rules.first.reason_code
    assert_empty host.requests
    assert_nil body.instance_variable_get(:@dup_calls)

    # Inside the declared bound the projection is copied and the rule
    # runs normally.
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([rule]),
      custom_rules: [custom_rule(max_request_bytes: 1 << 20)],
      facts: { "approvals" => ["a"] }, rule_host: host
    )
    assert_equal :ready, assessment.outcome
    assert_equal 1, body.instance_variable_get(:@dup_calls)
  end

  def test_over_limit_request_rejects_config_before_projection_copy
    # The config branch of the same measure-then-copy gate: validated
    # params that alone exceed the remaining budget reject the request
    # before the issue projection is even materialized.
    base = issue
    to_h_calls = 0
    spy_class = Class.new(Dan::Domain::Issue)
    spy_class.define_method(:to_h) { to_h_calls += 1; super() }
    target = spy_class.new(**base.members.to_h { |m| [m, base.public_send(m)] })
    rule = entry(type: "custom/design-approved", version: 1, params: { "blob" => "x" * 100 })
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }
    assessment = Engine.evaluate(
      target, readiness_policy([rule]),
      custom_rules: [custom_rule(max_request_bytes: 64)],
      facts: { "approvals" => ["a"] }, rule_host: host
    )
    assert_equal :unknown, assessment.outcome
    assert_equal "request_too_large", assessment.rules.first.reason_code
    assert_empty host.requests
    assert_equal 0, to_h_calls
  end

  def test_missing_input_evidence_fits_the_evidence_bound
    target = issue
    long_names = Array.new(10) { |i| "n#{i}-" + "x" * 500 }
    rule = entry(type: "custom/design-approved", version: 1, params: {})
    registration = Dan::Policy::CustomRule.new(
      id: "custom/design-approved", version: 1,
      argv: ["/opt/rules/design-check"], env_allowlist: [],
      inputs: long_names,
      limits: Dan::Policy::RuleLimits.new(
        max_request_bytes: 65_536, max_response_bytes: 65_536,
        max_wall_ms: 30_000, max_stderr_bytes: 8192
      )
    )
    assessment = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration], facts: {}
    )
    outcome = assessment.rules.first
    assert_equal "missing_input", outcome.reason_code
    assert_equal 10, outcome.evidence["missing_input_total"]
    refute_nil outcome.evidence
    assert_empty Dan::Schema.check_ref("dan.rule/v1#/$defs/evidence", outcome.evidence)
    assert_operator outcome.evidence["missing_inputs"].length, :<, 10
  end

  def test_issue_projection_validates_as_observed_issue
    wire = issue.to_h
    violations = Dan::Schema.check_ref("dan.snapshot/v1#/$defs/observedIssue", wire)
    assert_empty violations, violations.map(&:message).join("; ")
    assert_equal "open", wire["state"]
    assert_equal REPO["repository"], wire["repository"]["repository"]
    assert_equal 7, wire["display_number"]
  end

  def test_missing_input_evidence_is_bounded
    target = issue
    declared = (1..20).map { |i| "input#{i}" }
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    registration = custom_rule(inputs: declared)
    host = StubHost.new { |req| Observation.new(response: response_for(req), external: nil) }

    result = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: {}, rule_host: host
    )
    outcome = result.rules.first
    assert_equal :unknown, outcome.result
    assert_equal "missing_input", outcome.reason_code
    assert_equal 16, outcome.evidence["missing_inputs"].length
    assert_equal 20, outcome.evidence["missing_input_total"]
    assert_empty host.requests
    assert_empty Dan::Schema.check_ref("dan.rule/v1#/$defs/evidence", outcome.evidence)
    assert_empty Dan::Schema.check_ref(
      "dan.selection-record/v1#/$defs/ruleEvaluation", record_wire(outcome)
    )
  end

  def test_host_owned_response_cannot_mutate_recorded_evidence
    target = issue
    rule = entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" })
    registration = custom_rule(inputs: ["approvals"])
    retained = nil
    host = StubHost.new do |req|
      response = response_for(req, evidence: { "approvals" => ["alice"] })
      retained = response
      Observation.new(response: response, external: nil)
    end

    assessment = Engine.evaluate(
      target, readiness_policy([rule]), custom_rules: [registration],
      facts: { "approvals" => ["alice"] }, rule_host: host
    )
    outcome = assessment.rules.first
    assert_equal :ready, assessment.outcome
    assert_equal({ "approvals" => ["alice"] }, outcome.evidence)
    assert_predicate outcome.evidence, :frozen?
    assert_predicate outcome.evidence["approvals"], :frozen?
    assert_predicate outcome.reason_code, :frozen?
    refute_predicate retained, :frozen?

    # A host that keeps and mutates its response hash afterwards cannot
    # change the recorded evidence.
    retained["evidence"]["approvals"] << "mallory"
    assert_equal ["alice"], outcome.evidence["approvals"]
    assert_equal({ "approvals" => ["alice"] }, outcome.evidence)
  end

  def test_every_outcome_fits_the_record_rule_evaluation_schema
    target = issue
    passing = ->(_i, _p, _f) { RuleResult.new(result: :pass, reason_code: "section_present", evidence: { "section" => "Acceptance Criteria" }) }
    failing = ->(_i, _p, _f) { RuleResult.new(result: :fail, reason_code: "section_missing", evidence: nil) }
    raising = ->(_i, _p, _f) { raise ArgumentError, "bad" }
    malformed = ->(_i, _p, _f) { :pass }

    builtin_table = {
      "builtin/required_section" => passing,
      "builtin/required_label" => failing,
      "builtin/checklist_resolved" => raising,
      "builtin/non_empty_section" => malformed
    }
    builtin_rules = [
      entry(type: "builtin/required_section"),
      entry(type: "builtin/required_label", params: { "label" => "type:bug" }),
      entry(type: "builtin/checklist_resolved", params: {}),
      entry(type: "builtin/non_empty_section", params: { "section" => "Steps" }),
      entry(type: "builtin/decisions_resolved", params: { "section" => "Decisions", "allow_missing" => true, "require_rationale" => true }),
      entry(type: "builtin/required_section", version: 2),
      entry(type: "builtin/required_section", when_condition: { "label" => "type:bug" }),
      entry(type: "builtin/required_section", when_condition: { "label" => "type:never" })
    ]
    custom_rules = [
      custom_rule(inputs: ["approvals"]),
      custom_rule(id: "custom/other", inputs: []),
      custom_rule(id: "custom/tight", inputs: [], max_request_bytes: 1),
      custom_rule(id: "custom/tight-response", inputs: ["approvals"], max_response_bytes: 1)
    ]
    cyclic_params = {}
    cyclic_params["self"] = cyclic_params
    custom_entries = [
      entry(type: "custom/design-approved", version: 1, params: { "artifact" => "design.md" }),
      entry(type: "custom/other", version: 1, params: {}),
      entry(type: "custom/unregistered", version: 1, params: {}),
      entry(type: "custom/tight", version: 1, params: {}),
      entry(type: "custom/tight-response", version: 1, params: {}),
      entry(type: "custom/design-approved", version: 1, params: cyclic_params),
      entry(type: "bad\n", version: 1, params: {}),
      entry(type: "custom/design-approved", version: 0, params: {}),
      entry(type: "custom/design-approved", version: +"1", params: {})
    ]
    hosts = {
      "none" => nil,
      "raising" => RaisingHost.new,
      "missing_observation" => StubHost.new { |_req| Observation.new(response: nil, external: nil) },
      "misaddressed" => StubHost.new { |req| Observation.new(response: response_for(req).merge("request_id" => "req-other"), external: nil) },
      "bad_metadata" => StubHost.new { |req| Observation.new(response: response_for(req), external: { "executable" => { "id" => "h", "version" => 1 } }) },
      "malformed" => StubHost.new { |_req| Observation.new(response: "PASS", external: nil) },
      "passing" => StubHost.new { |req| Observation.new(response: response_for(req, evidence: { "approvals" => ["alice"] }), external: nil) }
    }

    outcomes = []
    [["labels", ["type:bug"]], ["unobserved", nil], ["other", ["type:feature"]]].each do |_label, labels|
      target_issue = issue(labels: labels)
      Engine.evaluate(
        target_issue,
        readiness_policy(builtin_rules + custom_entries),
        custom_rules: custom_rules, facts: {}, builtin_evaluators: builtin_table
      ).rules.each { |outcome| outcomes << outcome }
      hosts.each_value do |host|
        Engine.evaluate(
          target_issue,
          readiness_policy(custom_entries), custom_rules: custom_rules,
          facts: { "approvals" => ["alice"] }, rule_host: host
        ).rules.each { |outcome| outcomes << outcome }
      end
    end

    assert_operator outcomes.length, :>, 40
    reasons = outcomes.map(&:reason_code).uniq
    %w[not_applicable applicability_unknown rule_unavailable rule_exception
       malformed_rule_result unregistered_rule missing_input
       rule_host_unavailable rule_observation_missing rule_identity_mismatch
       malformed_rule_metadata malformed_rule_config request_too_large
       response_too_large section_present section_missing].each do |reason|
      assert_includes reasons, reason, "expected an outcome with reason #{reason}"
    end

    outcomes.each do |outcome|
      violations = Dan::Schema.check_ref(
        "dan.selection-record/v1#/$defs/ruleEvaluation", record_wire(outcome)
      )
      assert_empty violations,
                   "#{outcome.rule_id}/#{outcome.reason_code} does not fit ruleEvaluation: #{violations.map(&:message).join('; ')}"
    end
  end

  def record_wire(outcome)
    wire = {
      "rule_id" => outcome.rule_id,
      "rule_version" => outcome.rule_version,
      "applicability" => Dan::Domain::Results.wire(outcome.applicability),
      "result" => Dan::Domain::Results.wire(outcome.result),
      "reason_code" => outcome.reason_code,
      "evidence" => outcome.evidence,
      "config" => outcome.config
    }
    wire["external"] = outcome.external if outcome.external
    wire
  end

  def test_evidence_and_config_are_retained_per_rule
    target = issue
    params = { "section" => "Acceptance Criteria" }
    evaluator = ->(_i, _p, _f) { RuleResult.new(result: :pass, reason_code: "section_present", evidence: { "section" => "Acceptance Criteria" }) }
    assessment = Engine.evaluate(
      target,
      readiness_policy([
        entry(params: params),
        entry(type: "builtin/required_label", params: { "label" => "type:bug" })
      ]),
      builtin_evaluators: { "builtin/required_section" => evaluator }
    )
    assert_equal 2, assessment.rules.length
    first = assessment.rules.first
    assert_equal "builtin/required_section", first.rule_id
    assert_equal 1, first.rule_version
    assert_equal params, first.config
    assert_equal({ "section" => "Acceptance Criteria" }, first.evidence)
    second = assessment.rules.last
    assert_equal "builtin/required_label", second.rule_id
    assert_equal "rule_unavailable", second.reason_code
    assert_equal :unknown, assessment.outcome
  end
end
