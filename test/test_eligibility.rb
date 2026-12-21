# frozen_string_literal: true

require_relative "test_helper"

class TestEligibility < Minitest::Test
  REPO = { "host" => "github.com", "repository" => "opaque-repo-a" }.freeze
  OTHER_REPO = { "host" => "github.com", "repository" => "opaque-repo-b" }.freeze

  def identity(issue_id: "I_kwDO_1", repo: REPO)
    {
      "repository" => { "host" => repo["host"], "repository" => repo["repository"] },
      "issue" => issue_id
    }
  end

  def issue(labels: ["type:bug"], milestone: "v0.5", issue_id: "I_kwDO_1", display_number: 7, repo: REPO)
    Dan::Domain::Issue.new(
      ref: Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(
          repository: Dan::Domain::RepositoryRef.new(
            host: repo["host"], repository: repo["repository"]
          ),
          issue: issue_id
        ),
        display_number: display_number
      ),
      revision: "rev-1",
      content_digest: "a" * 64,
      title: "t", body: "b", labels: labels, milestone: milestone,
      state: :open, state_reason: nil,
      created_at: "2026-12-17T00:00:00Z", updated_at: "2026-12-17T00:00:00Z",
      in_flight: []
    )
  end

  # Builds a validated effective policy through the real loader/resolver
  # so eligibility runs against the same values the pipeline will see.
  def policy(exclusions: nil, readiness: nil, profiles: {}, custom_rules: nil, profile: nil, filter: nil)
    repository = {
      "readiness" => readiness || { "rules" => [], "allow_empty" => true }
    }
    repository["exclusions"] = exclusions if exclusions
    repository["custom_rules"] = custom_rules if custom_rules
    doc = {
      "schema" => "dan.config/v1",
      "repository_policy" => repository,
      "selection_profiles" => profiles
    }
    config = Dan::Policy::Loader.config(doc)
    if filter.nil?
      Dan::Policy::Resolver.resolve(config, profile_name: profile)
    else
      Dan::Policy::Resolver.resolve(config, profile_name: profile, filter: filter)
    end
  end

  def evaluate(target, effective_policy)
    Dan::Eligibility.evaluate(target, effective_policy)
  end

  def test_eligibility_truth_table
    excluded_labels = { "labels" => ["status:blocked", "type:meta"], "issues" => [] }
    excluded_issue = { "labels" => [], "issues" => [identity] }

    # Nothing configured: eligible with no reasons.
    open_policy = policy
    assert_equal :eligible, evaluate(issue, open_policy).result
    assert_empty evaluate(issue, open_policy).reasons

    # Standing exclusion by label.
    label_policy = policy(exclusions: excluded_labels)
    excluded = evaluate(issue(labels: ["type:bug", "status:blocked"]), label_policy)
    assert_equal :ineligible, excluded.result
    assert_equal ["standing_exclusion_label"], excluded.reasons
    assert_equal :eligible, evaluate(issue(labels: ["type:bug"]), label_policy).result

    # Standing exclusion by scoped identity: matches on identity, not on
    # the captured display number or on another repository's same id.
    issue_policy = policy(exclusions: excluded_issue)
    assert_equal :ineligible, evaluate(issue(display_number: 99), issue_policy).result
    assert_equal ["standing_exclusion_issue"], evaluate(issue, issue_policy).reasons
    assert_equal :eligible, evaluate(issue(issue_id: "I_kwDO_2"), issue_policy).result
    assert_equal :eligible, evaluate(issue(repo: OTHER_REPO), issue_policy).result

    # Both exclusions match: every reason is retained.
    both = policy(exclusions: { "labels" => ["status:blocked"], "issues" => [identity] })
    both_result = evaluate(issue(labels: ["status:blocked"]), both)
    assert_equal :ineligible, both_result.result
    assert_equal ["standing_exclusion_label", "standing_exclusion_issue"], both_result.reasons

    # Unobserved labels with configured label exclusions cannot prove
    # non-exclusion: UNKNOWN, never eligible.
    unobserved = evaluate(issue(labels: nil), label_policy)
    assert_equal :unknown, unobserved.result
    assert_equal ["exclusion_labels_unobserved"], unobserved.reasons
    # With no configured label exclusions, unobserved labels are irrelevant.
    assert_equal :eligible, evaluate(issue(labels: nil), policy).result

    # Filter: match / no_match / unknown / absent.
    bug_profile = { "bugs" => { "filter" => { "label" => "type:bug" } } }
    bug_policy = policy(profiles: bug_profile, profile: "bugs")
    assert_equal :eligible, evaluate(issue(labels: ["type:bug"]), bug_policy).result
    filtered = evaluate(issue(labels: ["type:feature"]), bug_policy)
    assert_equal :ineligible, filtered.result
    assert_equal ["filter_no_match"], filtered.reasons
    assert_equal :eligible, evaluate(issue(labels: ["type:feature"]), policy).result

    # Unknown filter predicate propagates UNKNOWN.
    unknown_filter = evaluate(issue(labels: nil), bug_policy)
    assert_equal :unknown, unknown_filter.result
    assert_equal ["filter_unknown"], unknown_filter.reasons

    # Explicit empty Filter is a deliberate widening: it replaces the
    # profile filter entirely and matches every issue.
    widened = policy(profiles: bug_profile, profile: "bugs", filter: { "all" => [] })
    assert_equal :eligible, evaluate(issue(labels: ["type:feature"]), widened).result

    # ...but it can never bypass standing exclusions.
    widened_excluded = policy(
      exclusions: excluded_labels,
      profiles: bug_profile, profile: "bugs",
      filter: { "all" => [] }
    )
    bypass = evaluate(issue(labels: ["status:blocked"]), widened_excluded)
    assert_equal :ineligible, bypass.result
    assert_equal ["standing_exclusion_label"], bypass.reasons

    # Definite ineligibility outranks an unknown check, and both reasons
    # are kept: excluded label + unknown filter, unknown exclusion + filter non-match.
    excluded_and_unknown = evaluate(issue(labels: ["status:blocked"]), policy(exclusions: excluded_labels, profiles: bug_profile, profile: "bugs"))
    assert_equal :ineligible, excluded_and_unknown.result
    assert_equal ["standing_exclusion_label", "filter_no_match"], excluded_and_unknown.reasons

    unknown_and_no_match = evaluate(issue(labels: nil), policy(exclusions: excluded_labels, profiles: bug_profile, profile: "bugs", filter: { "milestone" => "v9" }))
    assert_equal :ineligible, unknown_and_no_match.result
    assert_equal ["exclusion_labels_unobserved", "filter_no_match"], unknown_and_no_match.reasons

    # Unknown exclusion + unknown filter -> UNKNOWN with both reasons.
    unknown_and_unknown = evaluate(issue(labels: nil), policy(exclusions: excluded_labels, profiles: bug_profile, profile: "bugs", filter: { "label" => "type:bug" }))
    assert_equal :unknown, unknown_and_unknown.result
    assert_equal ["exclusion_labels_unobserved", "filter_unknown"], unknown_and_unknown.reasons
  end

  def test_reason_codes_are_valid_wire_ids
    reasons = [
      Dan::Eligibility::REASON_EXCLUSION_LABEL,
      Dan::Eligibility::REASON_EXCLUSION_ISSUE,
      Dan::Eligibility::REASON_LABELS_UNOBSERVED,
      Dan::Eligibility::REASON_FILTER_NO_MATCH,
      Dan::Eligibility::REASON_FILTER_UNKNOWN
    ]
    reasons.each do |reason|
      assert_empty Dan::Schema.check_ref("dan.rule/v1#/$defs/id", reason),
                   "#{reason} is not a valid reason id"
    end
  end

  def test_ineligible_issue_keeps_readiness_evidence
    evaluator = ->(_issue, _params, _facts) { Dan::Readiness::RuleResult.new(result: :pass, reason_code: "section_present", evidence: nil) }
    effective = policy(
      exclusions: { "labels" => ["status:blocked"], "issues" => [] },
      readiness: {
        "allow_empty" => false,
        "rules" => [
          { "type" => "builtin/required_section", "version" => 1, "params" => { "section" => "Acceptance Criteria" }, "when" => nil }
        ]
      }
    )

    rejected = issue(labels: ["status:blocked"])
    assessment = Dan::Eligibility.assess(
      rejected, effective,
      builtin_evaluators: { "builtin/required_section" => evaluator }
    )
    assert_equal :ineligible, assessment.scope.result
    assert_equal ["standing_exclusion_label"], assessment.scope.reasons
    assert_equal :ready, assessment.readiness.outcome
    assert_equal 1, assessment.readiness.rules.length
    assert_equal :pass, assessment.readiness.rules.first.result

    # Without an evaluator the readiness evidence is still recorded, as UNKNOWN.
    unknown = Dan::Eligibility.assess(rejected, effective, builtin_evaluators: {})
    assert_equal :ineligible, unknown.scope.result
    assert_equal :unknown, unknown.readiness.outcome
    assert_equal "rule_unavailable", unknown.readiness.rules.first.reason_code

    # Deterministic: the same inputs yield equal values.
    repeat = Dan::Eligibility.assess(
      rejected, effective,
      builtin_evaluators: { "builtin/required_section" => evaluator }
    )
    assert_equal assessment, repeat
  end

  def test_assess_carries_custom_rule_observation_for_rejected_issue
    host = Class.new do
      def observe(request)
        Dan::Readiness::Observation.new(
          response: {
            "schema" => "dan.rule/v1",
            "message" => "response",
            "request_id" => request["request_id"],
            "rule" => request["rule"],
            "result" => "PASS",
            "reason_code" => "approved",
            "reason" => nil,
            "evidence" => nil
          },
          external: nil
        )
      end
    end.new

    custom_rules = [
      {
        "id" => "custom/design-approved", "version" => 1,
        "argv" => ["/opt/rules/design-check", "--strict"],
        "env_allowlist" => ["RULES_HOME"],
        "inputs" => ["approvals"],
        "limits" => {
          "max_request_bytes" => 65_536, "max_response_bytes" => 65_536,
          "max_wall_ms" => 30_000, "max_stderr_bytes" => 8192
        }
      }
    ]
    readiness = {
      "allow_empty" => false,
      "rules" => [
        { "type" => "custom/design-approved", "version" => 1, "params" => { "artifact" => "design.md" }, "when" => nil }
      ]
    }
    effective = policy(
      readiness: readiness,
      custom_rules: custom_rules,
      profiles: { "bugs" => { "filter" => { "label" => "type:bug" } } },
      profile: "bugs"
    )

    assessment = Dan::Eligibility.assess(
      issue(labels: ["type:feature"]), effective,
      facts: { "approvals" => ["alice"] }, rule_host: host
    )
    assert_equal :ineligible, assessment.scope.result
    assert_equal ["filter_no_match"], assessment.scope.reasons
    assert_equal :ready, assessment.readiness.outcome
    assert_equal :pass, assessment.readiness.rules.first.result
    assert_equal "approved", assessment.readiness.rules.first.reason_code
  end
end
