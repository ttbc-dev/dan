# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "timeout"

class TestReadinessBuiltins < Minitest::Test
  Engine = Dan::Readiness::Engine
  RuleEntry = Dan::Policy::RuleEntry
  ReadinessPolicy = Dan::Policy::ReadinessPolicy
  Builtins = Dan::Readiness::Builtins
  RuleResult = Dan::Readiness::RuleResult

  FIXTURES = File.expand_path("fixtures/readiness", __dir__)
  CONFIG_FIXTURES = File.expand_path("fixtures/config", __dir__)
  EXAMPLE = File.expand_path("../docs/dan.config.example.yaml", __dir__)
  CONTRACT_DOC = File.expand_path("../docs/readiness-builtins-v1.md", __dir__)

  def fixture_cases
    JSON.parse(File.read(File.join(FIXTURES, "cases.json")))
  end

  def issue(body: "body", labels: ["type:bug"])
    Dan::Domain::Issue.new(
      ref: Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(
          repository: Dan::Domain::RepositoryRef.new(
            host: "github.com", repository: "opaque-repo-a"
          ),
          issue: "I_kwDO_1"
        ),
        display_number: 7
      ),
      revision: "rev-1",
      content_digest: "a" * 64,
      title: "t",
      body: body,
      labels: labels,
      milestone: nil,
      state: :open,
      state_reason: nil,
      created_at: "2026-12-17T00:00:00Z",
      updated_at: "2026-12-17T00:00:00Z",
      in_flight: []
    )
  end

  def entry(type, params, when_condition: nil)
    RuleEntry.new(type: type, version: 1, params: params, when: when_condition)
  end

  def evaluate_rule(type, params, target, when_condition: nil)
    policy = ReadinessPolicy.new(
      rules: [entry(type, params, when_condition: when_condition)],
      allow_empty: false
    )
    Engine.evaluate(target, policy).rules.first
  end

  def assert_expected(outcome, expected, label)
    assert_equal expected["result"].to_sym, outcome.result, label
    assert_equal expected["reason_code"], outcome.reason_code, label
    evidence = outcome.evidence || {}
    (expected["evidence"] || {}).each do |key, value|
      assert_equal value, evidence[key], label + " evidence " + key
    end
  end

  def test_missing_inputs_are_unknown
    missing_body = issue(body: nil, labels: ["type:bug"])
    [
      ["builtin/required_section", { "section" => "Acceptance Criteria" }],
      ["builtin/non_empty_section", { "section" => "Acceptance Criteria" }],
      ["builtin/checklist_resolved", { "section" => "Acceptance Criteria" }],
      ["builtin/decisions_resolved", {
        "section" => "Decisions required",
        "allow_missing" => true,
        "require_rationale" => true
      }]
    ].each do |type, params|
      outcome = evaluate_rule(type, params, missing_body)
      assert_equal :unknown, outcome.result, type
      assert_equal "missing_input", outcome.reason_code, type
      assert_equal({ "missing_inputs" => ["body"] }, outcome.evidence, type)
    end

    missing_labels = evaluate_rule("builtin/required_label", { "label" => "type:bug" }, issue(labels: nil))
    assert_equal :unknown, missing_labels.result
    assert_equal "missing_input", missing_labels.reason_code
    assert_equal({ "missing_inputs" => ["labels"] }, missing_labels.evidence)
  end

  def test_bounded_markdown_interpretation
    cases = fixture_cases["section_cases"]
    %w[
      heading_inside_fence_is_ignored
      heading_inside_tilde_fence_is_ignored
      heading_inside_unclosed_fence_is_ignored
      heading_inside_html_comment_is_ignored
      unclosed_comment_hides_rest
      indented_code_heading_is_not_section
      setext_heading_is_outside_bounded_subset
    ].each do |name|
      entry_case = cases.find { |item| item["name"] == name }
      refute_nil entry_case, name
      target = issue(body: entry_case["body"])
      required = evaluate_rule("builtin/required_section", { "section" => entry_case["section"] }, target)
      assert_expected(required, entry_case["required"], name)
    end

    # A line that starts with an HTML comment is a comment block line,
    # not a heading even when text follows the closing marker.
    comment_heading = evaluate_rule(
      "builtin/required_section",
      { "section" => "Acceptance Criteria" },
      issue(body: "<!-- note --> ## Acceptance Criteria\n")
    )
    assert_equal :fail, comment_heading.result
    assert_equal "section_missing", comment_heading.reason_code

    # A backtick fence with a backtick in its info string does not open
    # a fence, so the following ATX heading is interpreted normally.
    malformed_fence = evaluate_rule(
      "builtin/required_section",
      { "section" => "Acceptance Criteria" },
      issue(body: "``` `\n## Acceptance Criteria\n\ncontent\n")
    )
    assert_equal :pass, malformed_fence.result
    assert_equal "section_present", malformed_fence.reason_code

    # Adversarial body text stays data: fake headings, checkboxes and
    # decisions inside fences/comments never promote a result or raise.
    adversarial = issue(body: <<~MD)
      <!--
      ## Acceptance Criteria
      - [x] fake
      -->
      ```markdown
      ## Decisions required
      - [x] fake — option. rationale.
      - [ ] hidden
      ```
      ## Objective

      - [ ] real unchecked
    MD
    checklist = evaluate_rule("builtin/checklist_resolved", { "section" => "Acceptance Criteria" }, adversarial)
    assert_equal :fail, checklist.result
    assert_equal "section_missing", checklist.reason_code
    decisions = evaluate_rule(
      "builtin/decisions_resolved",
      { "section" => "Decisions required", "allow_missing" => false, "require_rationale" => true },
      adversarial
    )
    assert_equal :fail, decisions.result
    assert_equal "section_missing", decisions.reason_code
  end

  def test_section_rules_table
    fixture_cases["section_cases"].each do |entry_case|
      target = issue(body: entry_case["body"])
      params = { "section" => entry_case["section"] }
      required = evaluate_rule("builtin/required_section", params, target)
      assert_expected(required, entry_case["required"], entry_case["name"] + " required_section")
      non_empty = evaluate_rule("builtin/non_empty_section", params, target)
      assert_expected(non_empty, entry_case["non_empty"], entry_case["name"] + " non_empty_section")
    end
  end

  def test_required_label_table
    fixture_cases["label_cases"].each do |entry_case|
      target = issue(labels: entry_case["labels"])
      outcome = evaluate_rule("builtin/required_label", { "label" => entry_case["label"] }, target)
      assert_expected(outcome, entry_case["expected"], entry_case["name"])
    end
  end

  def test_checklist_resolved_table
    fixture_cases["checklist_cases"].each do |entry_case|
      target = issue(body: entry_case["body"])
      outcome = evaluate_rule("builtin/checklist_resolved", entry_case["params"], target)
      assert_expected(outcome, entry_case["expected"], entry_case["name"])
    end
  end

  def test_decisions_resolved_table
    fixture_cases["decision_cases"].each do |entry_case|
      target = issue(body: entry_case["body"])
      outcome = evaluate_rule("builtin/decisions_resolved", entry_case["params"], target)
      assert_expected(outcome, entry_case["expected"], entry_case["name"])
    end
  end

  def test_max_length_multibyte_section_evidence_stays_bounded
    section = "\u{1F600}" * 1024
    assert_equal 4096, section.bytesize
    target = issue(body: "## " + section + "\n\n- [x] pick \u2014 Option A. Reason.\n")
    outcomes = [
      evaluate_rule("builtin/required_section", { "section" => section }, target),
      evaluate_rule("builtin/non_empty_section", { "section" => section }, target),
      evaluate_rule("builtin/checklist_resolved", { "section" => section }, target),
      evaluate_rule(
        "builtin/decisions_resolved",
        { "section" => section, "allow_missing" => false, "require_rationale" => true },
        target
      )
    ]
    outcomes.each do |outcome|
      refute_equal "malformed_rule_result", outcome.reason_code, outcome.rule_id
      assert_equal :pass, outcome.result, outcome.rule_id
      violations = Dan::Schema.check_ref("dan.rule/v1#/$defs/evidence", outcome.evidence)
      assert_empty violations, outcome.rule_id + ": " + violations.map(&:message).join("; ")
      record_violations = Dan::Schema.check_ref(
        "dan.selection-record/v1#/$defs/ruleEvaluation", record_wire(outcome)
      )
      assert_empty record_violations,
                   outcome.rule_id + " record: " + record_violations.map(&:message).join("; ")
    end
  end

  def test_long_whitespace_runs_do_not_blow_up
    Timeout.timeout(5) do
      heading = evaluate_rule(
        "builtin/required_section",
        { "section" => "Acceptance Criteria" },
        issue(body: "## a" + (" " * 20_000) + "x\n")
      )
      assert_equal :fail, heading.result
      assert_equal "section_missing", heading.reason_code

      annotation = evaluate_rule(
        "builtin/decisions_resolved",
        { "section" => "Decisions required", "allow_missing" => false, "require_rationale" => true },
        issue(body: "## Decisions required\n\n- [x] a" + (" " * 20_000) + "x\n")
      )
      assert_equal :fail, annotation.result
      assert_equal "decisions_unresolved", annotation.reason_code
      assert_equal ["missing_chosen_option"], annotation.evidence["unresolved_kinds"]

      rationale = evaluate_rule(
        "builtin/decisions_resolved",
        { "section" => "Decisions required", "allow_missing" => false, "require_rationale" => true },
        issue(body: "## Decisions required\n\n- [x] a \u2014 Option" + (" " * 20_000) + "x\n")
      )
      assert_equal :fail, rationale.result
      assert_equal "decisions_unresolved", rationale.reason_code
      assert_equal ["missing_rationale"], rationale.evidence["unresolved_kinds"]

      inline_comments = evaluate_rule(
        "builtin/checklist_resolved",
        { "section" => "Acceptance Criteria" },
        issue(body: "## Acceptance Criteria\n\n" + ("<!-- -->" * 5000) + "\n")
      )
      assert_equal :fail, inline_comments.result
      assert_equal "checklist_missing", inline_comments.reason_code
    end
  end

  def test_all_outcomes_fit_rule_and_record_contracts
    outcomes = []
    data = fixture_cases
    data["section_cases"].each do |entry_case|
      target = issue(body: entry_case["body"])
      params = { "section" => entry_case["section"] }
      outcomes << evaluate_rule("builtin/required_section", params, target)
      outcomes << evaluate_rule("builtin/non_empty_section", params, target)
    end
    data["label_cases"].each do |entry_case|
      outcomes << evaluate_rule(
        "builtin/required_label",
        { "label" => entry_case["label"] },
        issue(labels: entry_case["labels"])
      )
    end
    data["checklist_cases"].each do |entry_case|
      outcomes << evaluate_rule("builtin/checklist_resolved", entry_case["params"], issue(body: entry_case["body"]))
    end
    data["decision_cases"].each do |entry_case|
      outcomes << evaluate_rule("builtin/decisions_resolved", entry_case["params"], issue(body: entry_case["body"]))
    end
    outcomes << evaluate_rule("builtin/required_section", { "section" => "Acceptance Criteria" }, issue(body: nil))
    outcomes << evaluate_rule("builtin/required_label", { "label" => "type:bug" }, issue(labels: nil))
    outcomes << evaluate_rule("builtin/required_section", {}, issue)
    outcomes << evaluate_rule("builtin/required_label", { "label" => "" }, issue)

    assert_operator outcomes.length, :>, 40
    outcomes.each do |outcome|
      if outcome.evidence
        evidence_violations = Dan::Schema.check_ref("dan.rule/v1#/$defs/evidence", outcome.evidence)
        assert_empty evidence_violations,
                     outcome.rule_id + "/" + outcome.reason_code + " evidence: " +
                       evidence_violations.map(&:message).join("; ")
      end
      record_violations = Dan::Schema.check_ref(
        "dan.selection-record/v1#/$defs/ruleEvaluation", record_wire(outcome)
      )
      assert_empty record_violations,
                   outcome.rule_id + "/" + outcome.reason_code + " record: " +
                     record_violations.map(&:message).join("; ")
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

  def test_invalid_params_fail_closed
    target = issue
    # Shallow-contract violations (missing/wrong-typed/unknown params):
    # rejected by the engine's param contract before any evaluator runs,
    # so the outcome is malformed_rule_config with no evaluator evidence.
    shallow = [
      ["builtin/required_section", {}],
      ["builtin/required_section", { "section" => "Acceptance Criteria", "extra" => true }],
      ["builtin/checklist_resolved", { "section" => "Acceptance Criteria", "bogus" => 1 }],
      ["builtin/decisions_resolved", { "section" => "Decisions required", "allow_missing" => true }],
      ["builtin/decisions_resolved", {
        "section" => "Decisions required", "allow_missing" => "yes", "require_rationale" => true
      }],
      # Past the recorded config bound (boundedJson scalar max 1024).
      ["builtin/non_empty_section", { "section" => "x" * 1025 }],
      # A control character in a param cannot be recorded as outcome
      # config (boundedJson), so the engine rejects it as malformed.
      ["builtin/required_label", { "label" => "bad\u0000label" }]
    ]
    shallow.each do |type, params|
      outcome = evaluate_rule(type, params, target)
      assert_equal :unknown, outcome.result, type
      assert_equal "malformed_rule_config", outcome.reason_code, type
      assert_nil outcome.evidence, type
    end

    # Grammar violations (shallow-conforming params past the section/label
    # text contracts): rejected by the evaluator, invalid_rule_config.
    invalid = [
      ["builtin/required_section", { "section" => "" }],
      ["builtin/required_section", { "section" => "a\nb" }],
      ["builtin/required_label", { "label" => "" }],
      ["builtin/checklist_resolved", { "section" => "" }]
    ]
    invalid.each do |type, params|
      outcome = evaluate_rule(type, params, target)
      assert_equal :unknown, outcome.result, type
      assert_equal "invalid_rule_config", outcome.reason_code, type
      expected_param = type == "builtin/required_label" ? "label" : "section"
      assert_equal({ "param" => expected_param }, outcome.evidence, type)
    end

    expectations = {
      "readiness-empty-section.json" => "rule param violates constraint",
      "readiness-bad-label.json" => "rule param violates constraint"
    }
    expectations.each do |name, code|
      doc = JSON.parse(File.read(File.join(CONFIG_FIXTURES, "invalid", name)))
      error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(doc) }
      assert_includes error.violations.map(&:code), code, name
    end

    base = JSON.parse(File.read(File.join(CONFIG_FIXTURES, "valid-minimal.json")))
    loader_cases = [
      ["builtin/required_section", { "section" => "a\nb" }],
      ["builtin/checklist_resolved", { "section" => "" }],
      ["builtin/decisions_resolved", {
        "section" => "a\nb", "allow_missing" => false, "require_rationale" => true
      }],
      ["builtin/required_label", { "label" => "x" * 257 }]
    ]
    loader_cases.each do |type, params|
      doc = JSON.parse(JSON.generate(base))
      doc["repository_policy"]["readiness"] = {
        "rules" => [{ "type" => type, "version" => 1, "params" => params, "when" => nil }],
        "allow_empty" => false
      }
      error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(doc) }
      assert_includes error.violations.map(&:code), "rule param violates constraint", type
    end
  end

  def test_evaluation_is_deterministic_and_non_mutating
    body = "## Acceptance Criteria\n\n- [x] one\n\n## Decisions required\n\n- [x] pick — Option A. Because.\n"
    labels = ["type:bug"]
    target = issue(body: body, labels: labels)
    params = { "section" => "Decisions required", "allow_missing" => false, "require_rationale" => true }
    facts = { "unused" => ["value"] }

    policy = ReadinessPolicy.new(
      rules: [
        entry("builtin/required_section", { "section" => "Acceptance Criteria" }),
        entry("builtin/checklist_resolved", { "section" => "Acceptance Criteria" }),
        entry("builtin/decisions_resolved", params)
      ],
      allow_empty: false
    )
    first = Engine.evaluate(target, policy, facts: facts)
    second = Engine.evaluate(target, policy, facts: facts)
    assert_equal first, second
    assert_equal :ready, first.outcome
    assert_predicate first, :frozen?
    assert_predicate first.rules, :frozen?
    assert first.rules.all? { |outcome| outcome.evidence.nil? || outcome.evidence.frozen? }
    refute_predicate params, :frozen?
    refute_predicate facts["unused"], :frozen?
    assert_equal body, target.body
    assert_equal ["type:bug"], labels

    mutable_section = +"Acceptance Criteria"
    mutable_label = +"type:bug"
    mutable_policy = ReadinessPolicy.new(
      rules: [
        entry("builtin/required_section", { "section" => mutable_section }),
        entry("builtin/required_label", { "label" => mutable_label })
      ],
      allow_empty: false
    )
    mutable_outcome = Engine.evaluate(target, mutable_policy)
    assert_equal :ready, mutable_outcome.outcome
    refute_predicate mutable_section, :frozen?
    refute_predicate mutable_label, :frozen?
    refute_predicate mutable_policy.rules.first.params["section"], :frozen?
  end

  def test_public_example_and_contract_cover_all_builtins
    doc = Dan::Policy::DataSource.load_yaml(File.read(EXAMPLE))
    config = Dan::Policy::Loader.config(doc)
    types = config.repository_policy.readiness.rules.map(&:type)
    Dan::Readiness::BUILTIN_RULES.each_key do |rule_id|
      assert_includes types, rule_id, "example config must exercise " + rule_id
    end

    assert File.file?(CONTRACT_DOC), "contract document missing"
    text = File.read(CONTRACT_DOC)
    Dan::Readiness::BUILTIN_RULES.each_key do |rule_id|
      assert_includes text, rule_id
    end
    %w[
      section_present section_missing section_empty section_non_empty
      label_present label_missing missing_input invalid_rule_config
      checklist_complete checklist_unresolved checklist_missing
      decisions_complete decisions_unresolved
      section_missing_allowed no_decisions_required
    ].each do |reason|
      assert_includes text, reason, "contract document must document reason " + reason
    end
  end
end
