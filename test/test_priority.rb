# frozen_string_literal: true

require_relative "test_helper"

class TestPriority < Minitest::Test
  REPO_A = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets").freeze
  REPO_B = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/parts").freeze

  def issue(ident:, repo: REPO_A, number: 1, created_at: "2026-12-01T00:00:00Z",
            labels: [], milestone: nil)
    Dan::Domain::Issue.new(
      ref: Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(repository: repo, issue: ident),
        display_number: number
      ),
      revision: "rev-1", content_digest: "ab" * 32, title: "t", body: "b",
      labels: labels, milestone: milestone, state: :open, state_reason: nil,
      created_at: created_at, updated_at: "2026-12-01T00:00:00Z",
      in_flight: []
    )
  end

  def rule(when_condition, mandatory: false)
    Dan::Policy::PriorityRule.new(when: when_condition, mandatory: mandatory)
  end

  def policy(rules, order_by: nil)
    Dan::Policy::PriorityPolicy.new(rules: rules, order_by: order_by)
  end

  def order(field, direction)
    Dan::Policy::OrderBy.new(field: field, direction: direction)
  end

  def rank(issues, pol = nil, max_candidates: 32)
    Dan::Priority.rank(issues: issues, policy: pol, max_candidates: max_candidates)
  end

  def evaluation(result, ident)
    result.evaluations.find { |entry| entry.identity.issue == ident }
  end

  # INV-002: first definite match wins; unmatched takes the default tier.
  def test_first_match_wins_and_unmatched_takes_default_tier
    pol = policy([
      rule({ "label" => "severity:critical" }),
      rule({ "milestone" => "v0.5" }),
      rule({ "label" => "type:bug" })
    ])
    critical = issue(ident: "I_1", labels: ["severity:critical", "type:bug"], milestone: "v0.5")
    milestone = issue(ident: "I_2", milestone: "v0.5", labels: ["type:bug"])
    bug = issue(ident: "I_3", labels: ["type:bug"])
    other = issue(ident: "I_4", labels: ["type:feature"])

    result = rank([critical, milestone, bug, other], pol)

    assert_nil result.failure
    assert_equal [0, 0, false], evaluation(result, "I_1").to_h.values_at(:tier, :rule_index, :predicate_unknown)
    assert_equal [1, 1, false], evaluation(result, "I_2").to_h.values_at(:tier, :rule_index, :predicate_unknown)
    assert_equal [2, 2, false], evaluation(result, "I_3").to_h.values_at(:tier, :rule_index, :predicate_unknown)
    assert_equal [3, nil, false], evaluation(result, "I_4").to_h.values_at(:tier, :rule_index, :predicate_unknown)
    assert_equal %w[I_1 I_2 I_3 I_4], result.ordered.map { |entry| entry.identity.issue }
  end

  # INV-002: UNKNOWN never matches; a definite match after an earlier
  # UNKNOWN yields the default tier with predicate_unknown (no rule_index).
  def test_unknown_before_match_yields_default_tier_with_diagnostic
    pol = policy([
      rule({ "label" => "severity:critical" }),
      rule({ "milestone" => "v0.5" })
    ])
    unobserved_labels = issue(ident: "I_1", labels: nil, milestone: "v0.5")

    result = rank([unobserved_labels], pol)

    assert_nil result.failure
    entry = evaluation(result, "I_1")
    assert_equal 2, entry.tier
    assert_nil entry.rule_index
    assert_equal true, entry.predicate_unknown
  end

  # INV-002: a definite match before an UNKNOWN predicate short-circuits.
  def test_match_before_unknown_short_circuits
    pol = policy([
      rule({ "label" => "severity:critical" }),
      rule({ "label" => "type:bug" })
    ])
    critical = issue(ident: "I_1", labels: ["severity:critical"])

    result = rank([critical], pol)

    entry = evaluation(result, "I_1")
    assert_equal 0, entry.tier
    assert_equal 0, entry.rule_index
    assert_equal false, entry.predicate_unknown
  end

  # INV-002: an UNKNOWN predicate that matches no rule yields the default
  # tier with the diagnostic.
  def test_unknown_only_yields_default_tier_with_diagnostic
    pol = policy([rule({ "label" => "severity:critical" })])
    unobserved = issue(ident: "I_1", labels: nil)

    result = rank([unobserved], pol)

    entry = evaluation(result, "I_1")
    assert_equal 1, entry.tier
    assert_nil entry.rule_index
    assert_equal true, entry.predicate_unknown
  end

  # INV-002: zero configured rules puts every candidate in tier 0.
  def test_zero_rules_default_tier_zero
    result = rank([issue(ident: "I_1")], policy([]))

    entry = evaluation(result, "I_1")
    assert_equal 0, entry.tier
    assert_nil entry.rule_index
    assert_equal false, entry.predicate_unknown
  end

  # INV-003: an UNKNOWN predicate on a mandatory rule fails the invocation
  # top-level; ordered/selected are empty while evaluations keep evidence.
  def test_mandatory_unknown_predicate_fails_invocation
    pol = policy([rule({ "label" => "severity:critical" }, mandatory: true)])
    unobserved = issue(ident: "I_1", labels: nil)
    other = issue(ident: "I_2", labels: ["type:feature"])

    result = rank([unobserved, other], pol)

    refute_nil result.failure
    assert_equal "mandatory_predicate_unknown", result.failure.reason_code
    assert_equal 0, result.failure.rule_index
    assert_equal "I_1", result.failure.identity.issue
    assert_empty result.ordered
    assert_empty result.selected
    assert_equal 2, result.evaluations.length
    entry = evaluation(result, "I_1")
    assert_equal 1, entry.tier
    assert_nil entry.rule_index
    assert_equal true, entry.predicate_unknown
  end

  # INV-003: the same UNKNOWN predicate without the mandatory declaration
  # does not fail the invocation.
  def test_non_mandatory_unknown_predicate_does_not_fail
    pol = policy([rule({ "label" => "severity:critical" })])
    result = rank([issue(ident: "I_1", labels: nil)], pol)

    assert_nil result.failure
    assert_equal 1, result.selected.length
  end

  # INV-004: a missing created_at among ranked candidates fails the
  # invocation; there is no identity-ordering fallback.
  def test_missing_sort_fact_fails_invocation
    first = issue(ident: "I_1", created_at: "2026-12-01T00:00:00Z")
    missing = issue(ident: "I_2", created_at: nil)

    result = rank([first, missing], policy([]))

    refute_nil result.failure
    assert_equal "missing_sort_fact", result.failure.reason_code
    assert_nil result.failure.rule_index
    assert_equal "I_2", result.failure.identity.issue
    assert_empty result.ordered
    assert_empty result.selected
    assert_equal 2, result.evaluations.length
  end

  # FIND-001: rule failures (mandatory unknown predicate) take precedence
  # over sort-fact failures and the reported failure is deterministic.
  def test_mandatory_failure_takes_precedence_over_missing_sort_fact
    pol = policy([rule({ "label" => "severity:critical" }, mandatory: true)])
    mandatory_unknown = issue(ident: "I_1", labels: nil, created_at: "2026-12-01T00:00:00Z")
    missing_created = issue(ident: "I_2", labels: ["type:feature"], created_at: nil)

    result = rank([missing_created, mandatory_unknown], pol)

    refute_nil result.failure
    assert_equal "mandatory_predicate_unknown", result.failure.reason_code
    assert_equal 0, result.failure.rule_index
    assert_equal "I_1", result.failure.identity.issue
    assert_empty result.ordered
    assert_empty result.selected
  end

  # INV-004: a malformed created_at is a missing sort fact, never parsed
  # loosely or replaced by identity order.
  def test_malformed_created_at_fails_invocation
    malformed = issue(ident: "I_1", created_at: "2026-12-01T00:00:00+09:00")
    result = rank([malformed], policy([]))

    assert_equal "missing_sort_fact", result.failure.reason_code
    assert_equal "I_1", result.failure.identity.issue
  end

  # INV-004: when the sort field is identity, created_at is not required.
  def test_identity_sort_does_not_require_created_at
    first = issue(ident: "I_1", created_at: nil)
    second = issue(ident: "I_2", created_at: nil)

    result = rank([second, first], policy([], order_by: order(:identity, :asc)))

    assert_nil result.failure
    assert_equal %w[I_1 I_2], result.ordered.map { |entry| entry.identity.issue }
  end

  # INV-004: pre-eliminated issues are not inputs and need no sort fact.
  def test_pre_eliminated_issue_without_sort_fact_does_not_matter
    ranked = issue(ident: "I_1", created_at: "2026-12-01T00:00:00Z")
    result = rank([ranked], policy([]))

    assert_nil result.failure
    assert_equal %w[I_1], result.selected.map { |entry| entry.identity.issue }
  end

  # INV-004, INV-005: fractional seconds compare chronologically, not
  # lexicographically across a missing fraction.
  def test_created_at_fractional_seconds_compare_chronologically
    whole = issue(ident: "I_1", created_at: "2026-12-01T00:00:00Z")
    half = issue(ident: "I_2", created_at: "2026-12-01T00:00:00.5Z")
    later = issue(ident: "I_3", created_at: "2026-12-01T00:00:01Z")

    asc = rank([later, half, whole], policy([], order_by: order(:created_at, :asc)))
    assert_equal %w[I_1 I_2 I_3], asc.ordered.map { |entry| entry.identity.issue }

    desc = rank([whole, half, later], policy([], order_by: order(:created_at, :desc)))
    assert_equal %w[I_3 I_2 I_1], desc.ordered.map { |entry| entry.identity.issue }
  end

  # INV-005: cross-repository ties fall back to scoped identity UTF-8 byte
  # order; identity direction reverses the field, not the tiebreaker.
  def test_cross_repository_ties_use_scoped_identity_order
    a = issue(ident: "I_9", repo: REPO_A, created_at: "2026-12-01T00:00:00Z")
    b = issue(ident: "I_1", repo: REPO_B, created_at: "2026-12-01T00:00:00Z")

    asc = rank([b, a], policy([], order_by: order(:created_at, :asc)))
    # "acme/parts" sorts before "acme/widgets" in UTF-8 byte order.
    assert_equal %w[I_1 I_9], asc.ordered.map { |entry| entry.identity.issue }

    by_identity_desc = rank([a, b], policy([], order_by: order(:identity, :desc)))
    assert_equal %w[I_9 I_1], by_identity_desc.ordered.map { |entry| entry.identity.issue }
  end

  # INV-005: identical inputs in any order yield identical rankings.
  def test_permutation_invariance
    pol = policy([
      rule({ "label" => "severity:critical" }),
      rule({ "milestone" => "v0.5" })
    ], order_by: order(:created_at, :asc))
    issues = [
      issue(ident: "I_1", created_at: "2026-12-01T00:00:02Z", labels: ["severity:critical"]),
      issue(ident: "I_2", created_at: "2026-12-01T00:00:01Z", milestone: "v0.5"),
      issue(ident: "I_3", created_at: "2026-12-01T00:00:01Z"),
      issue(ident: "I_4", repo: REPO_B, created_at: "2026-12-01T00:00:01Z")
    ]

    forward = rank(issues, pol)
    backward = rank(issues.reverse, pol)
    rotated = rank(issues.rotate(2), pol)

    assert_equal forward.to_h, backward.to_h
    assert_equal forward.to_h, rotated.to_h
    assert_equal forward.to_h, rank(issues, pol).to_h
  end

  # INV-005: absent order_by defaults to created_at ascending; a nil
  # policy puts every candidate in tier 0.
  def test_default_sort_and_default_policy
    later = issue(ident: "I_1", created_at: "2026-12-02T00:00:00Z")
    earlier = issue(ident: "I_2", created_at: "2026-12-01T00:00:00Z")

    explicit_default = rank([later, earlier], policy([]))
    assert_equal %w[I_2 I_1], explicit_default.ordered.map { |entry| entry.identity.issue }
    assert_equal 0, evaluation(explicit_default, "I_1").tier

    no_policy = rank([later, earlier], nil)
    assert_equal explicit_default.to_h, no_policy.to_h
  end

  # INV-006: max_candidates caps only the returned selection; ordered and
  # evaluations keep the full scope.
  def test_max_candidates_caps_output_only
    pol = policy([rule({ "label" => "severity:critical" })])
    issues = [
      issue(ident: "I_1", labels: ["severity:critical"]),
      issue(ident: "I_2", labels: ["severity:critical"]),
      issue(ident: "I_3", labels: ["type:feature"])
    ]

    result = rank(issues, pol, max_candidates: 1)

    assert_equal 3, result.evaluations.length
    assert_equal 3, result.ordered.length
    assert_equal %w[I_1], result.selected.map { |entry| entry.identity.issue }
  end

  # INV-006: lower tiers fill the selection when higher tiers run out.
  def test_lower_tier_fallback
    pol = policy([rule({ "label" => "severity:critical" })])
    issues = [
      issue(ident: "I_1", labels: ["severity:critical"]),
      issue(ident: "I_2", labels: ["type:feature"])
    ]

    result = rank(issues, pol, max_candidates: 2)
    assert_equal %w[I_1 I_2], result.selected.map { |entry| entry.identity.issue }
  end

  # INV-006: max_candidates is bounded 1..32.
  def test_max_candidates_bounds
    assert_raises(ArgumentError) { rank([], policy([]), max_candidates: 0) }
    assert_raises(ArgumentError) { rank([], policy([]), max_candidates: 33) }
    assert_raises(ArgumentError) { rank([], policy([]), max_candidates: "1") }
  end

  # INV-007: inputs are never mutated or frozen.
  def test_input_immutability
    issues = [issue(ident: "I_1"), issue(ident: "I_2")]
    rules = [rule({ "label" => "severity:critical" })]
    pol = policy(rules, order_by: order(:created_at, :asc))
    original = issues.map(&:to_h)

    result = rank(issues, pol)
    assert result.ordered

    assert_equal original, issues.map(&:to_h)
    refute issues.frozen?
    refute rules.frozen?
  end

  # INV-008: priority ranks exactly its inputs; a rule naming a gated-out
  # identity never adds that issue.
  def test_priority_never_bypasses_gates
    gated_out = Dan::Domain::IssueIdentity.new(repository: REPO_A, issue: "I_gated")
    pol = policy([rule({ "issue" => {
      "repository" => { "host" => "github.com", "repository" => "acme/widgets" },
      "issue" => "I_gated"
    } })])
    candidate = issue(ident: "I_1")

    result = rank([candidate], pol)

    assert_equal %w[I_1], result.selected.map { |entry| entry.identity.issue }
    assert_nil result.evaluations.find { |entry| entry.identity == gated_out }
  end

  # Contract violation: unknown order_by grammar is rejected, not guessed.
  def test_unknown_order_by_is_rejected
    assert_raises(ArgumentError) do
      rank([issue(ident: "I_1")], policy([], order_by: order(:magic, :asc)))
    end
    assert_raises(ArgumentError) do
      rank([issue(ident: "I_1")], policy([], order_by: order(:created_at, :sideways)))
    end
  end

  # Empty candidate set is a valid empty ranking.
  def test_empty_candidates
    result = rank([], policy([rule({ "label" => "severity:critical" })]))

    assert_nil result.failure
    assert_empty result.evaluations
    assert_empty result.ordered
    assert_empty result.selected
  end
end
