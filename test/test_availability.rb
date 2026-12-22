# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestAvailability < Minitest::Test
  FIXTURES = File.expand_path("fixtures/availability", __dir__)
  REPO_A = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets").freeze
  REPO_B = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/parts").freeze

  def cases
    JSON.parse(File.read(File.join(FIXTURES, "cases.json")))["cases"]
  end

  def decode_issue(entry)
    ref = Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(
        repository: Dan::Domain::RepositoryRef.new(
          host: entry["repository"]["host"], repository: entry["repository"]["repository"]
        ),
        issue: entry["issue"]
      ),
      display_number: entry["display_number"]
    )
    Dan::Domain::Loader.decode_issue(ref, entry)
  end

  def decode_exclusion(entry)
    Dan::Domain::Loader.decode_issue_ref(entry)
  end

  def decode_coverage(entry)
    Dan::Domain::Coverage.new(
      issues: entry["issues"].to_sym,
      dependencies: entry["dependencies"].to_sym,
      in_flight: entry["in_flight"].to_sym
    )
  end

  def issue(ident:, repo: REPO_A, number: 1, state: :open, state_reason: nil,
            in_flight: [], labels: [], milestone: nil)
    Dan::Domain::Issue.new(
      ref: Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(repository: repo, issue: ident),
        display_number: number
      ),
      revision: "rev-1", content_digest: "ab" * 32, title: "t", body: "b",
      labels: labels, milestone: milestone, state: state, state_reason: state_reason,
      created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z",
      in_flight: in_flight
    )
  end

  def coverage(in_flight: :complete)
    Dan::Domain::Coverage.new(
      issues: :complete, dependencies: :complete, in_flight: in_flight
    )
  end

  def exclusion(ident:, repo: REPO_A, number: nil)
    Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(repository: repo, issue: ident),
      display_number: number
    )
  end

  def fact(state)
    Dan::Domain::InFlightFact.new(kind: "pull_request", ref: "PR_1", state: state)
  end

  # Fixture cases: every documented availability outcome and reason set.
  def test_fixture_cases
    cases.each do |entry|
      result = Dan::Availability.evaluate(
        decode_issue(entry["issue"]),
        coverage: decode_coverage(entry["coverage"]),
        exclusions: entry["exclusions"].map { |ref| decode_exclusion(ref) }
      )
      assert_equal entry["expected"]["result"], result.result.to_s,
                   "result mismatch for case #{entry['name']}"
      assert_equal entry["expected"]["reasons"], result.reasons,
                   "reasons mismatch for case #{entry['name']}"
    end
  end

  # INV-005: the availability result equals the frozen record verification
  # fold (Dan::Selection.availability_aggregate) for every fixture case.
  # The excluded flag comes from the same exclusion_match helper the
  # pipeline uses, so matching semantics have one source of truth.
  def test_record_fold_parity
    cases.each do |entry|
      observed = decode_issue(entry["issue"])
      exclusions = entry["exclusions"].map { |ref| decode_exclusion(ref) }
      excluded = Dan::Availability.exclusion_match(observed, exclusions).excluded?
      expected_fold = Dan::Selection.availability_aggregate(
        observed, decode_coverage(entry["coverage"]), excluded
      )
      actual = Dan::Availability.evaluate(
        observed, coverage: decode_coverage(entry["coverage"]), exclusions: exclusions
      )
      assert_equal expected_fold, actual.result,
                   "record fold mismatch for case #{entry['name']}"
    end
  end

  # FIND-001: exclusion_match exposes both match kinds independently.
  def test_exclusion_match_reports_both_kinds
    observed = issue(ident: "I_1", number: 7)
    match = Dan::Availability.exclusion_match(
      observed, [exclusion(ident: "I_1", number: nil), exclusion(ident: "I_2", number: 7)]
    )

    assert_equal true, match.by_identity
    assert_equal true, match.by_number
    assert_predicate match, :excluded?

    none = Dan::Availability.exclusion_match(observed, [])
    assert_equal false, none.by_identity
    assert_equal false, none.by_number
    refute_predicate none, :excluded?

    # The helper also accepts a Domain::IssueRef — the selection-record
    # verifier matches on retained refs through this same code path.
    as_ref = Dan::Domain::IssueRef.new(
      identity: observed.identity, display_number: observed.display_number
    )
    ref_match = Dan::Availability.exclusion_match(
      as_ref, [exclusion(ident: "I_1", number: nil)]
    )
    assert_predicate ref_match, :excluded?
    assert_raises(ArgumentError) { Dan::Availability.exclusion_match("not-an-issue", []) }
  end

  # INV-002 (unit): a display number in another repository never collides.
  def test_cross_repository_display_number_does_not_collide
    observed = issue(ident: "I_1", repo: REPO_A, number: 1)
    match = Dan::Availability.exclusion_match(
      observed, [exclusion(ident: "I_2", repo: REPO_B, number: 1)]
    )

    refute_predicate match, :excluded?
    result = Dan::Availability.evaluate(
      observed, coverage: coverage,
      exclusions: [exclusion(ident: "I_2", repo: REPO_B, number: 1)]
    )
    assert_equal :available, result.result
  end

  # Needs context: issue.state is a Symbol; a string state fails closed, never
  # promotes to AVAILABLE.
  def test_string_issue_state_fails_closed
    observed = Dan::Domain::Issue.new(
      ref: Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(repository: REPO_A, issue: "I_1"),
        display_number: 1
      ),
      revision: "rev-1", content_digest: "ab" * 32, title: "t", body: "b",
      labels: [], milestone: nil, state: "open", state_reason: nil,
      created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z",
      in_flight: []
    )
    result = Dan::Availability.evaluate(observed, coverage: coverage)

    assert_equal :blocked, result.result
    assert_equal ["issue_state_not_selectable"], result.reasons
  end

  # INV-002: identity exclusion blocks even when the display number differs.
  def test_identity_exclusion_ignores_display_number
    observed = issue(ident: "I_1", number: 7)
    result = Dan::Availability.evaluate(
      observed, coverage: coverage,
      exclusions: [exclusion(ident: "I_1", number: 99)]
    )

    assert_equal :blocked, result.result
    assert_equal ["caller_excluded_identity"], result.reasons
  end

  # INV-002: both identity and number matches are recorded independently.
  def test_identity_and_number_reasons_are_both_recorded
    observed = issue(ident: "I_1", number: 7)
    result = Dan::Availability.evaluate(
      observed, coverage: coverage,
      exclusions: [exclusion(ident: "I_1", number: nil), exclusion(ident: "I_2", number: 7)]
    )

    assert_equal :blocked, result.result
    assert_equal ["caller_excluded_identity", "caller_excluded_display_number"], result.reasons
  end

  # INV-003: an active fact outranks unknown evidence but all reasons stay.
  def test_active_fact_with_unknown_coverage_keeps_both_reasons
    observed = issue(ident: "I_1", in_flight: [fact("open"), fact(nil)])
    result = Dan::Availability.evaluate(observed, coverage: coverage(in_flight: :incomplete))

    assert_equal :blocked, result.result
    assert_equal ["active_in_flight", "in_flight_state_unknown", "in_flight_coverage_incomplete"],
                 result.reasons
  end

  # INV-004: policy selectable_states is honored (default [:open]).
  def test_policy_selectable_states
    closed = issue(ident: "I_1", state: :closed, state_reason: "completed")
    policy = Dan::Policy::AvailabilityPolicy.new(selectable_states: [:open, :closed].freeze)

    default_result = Dan::Availability.evaluate(closed, coverage: coverage)
    assert_equal :blocked, default_result.result

    policy_result = Dan::Availability.evaluate(closed, coverage: coverage, policy: policy)
    assert_equal :available, policy_result.result
    assert_empty policy_result.reasons
  end

  # INV-006: availability has no priority input; active work blocks even for
  # an issue carrying priority-style labels and a milestone.
  def test_availability_ignores_priority
    prioritized = issue(
      ident: "I_1", labels: ["severity:critical"], milestone: "v0.5",
      in_flight: [fact("open")]
    )
    result = Dan::Availability.evaluate(prioritized, coverage: coverage)

    assert_equal :blocked, result.result
    assert_equal ["active_in_flight"], result.reasons
  end

  # INV-007: inputs are never mutated or frozen.
  def test_input_immutability
    observed = issue(ident: "I_1", in_flight: [fact("open")])
    exclusions = [exclusion(ident: "I_2", number: 1)]
    cov = coverage
    original = [observed.to_h, exclusions.map(&:display_number)]

    result = Dan::Availability.evaluate(observed, coverage: cov, exclusions: exclusions)
    assert_equal :blocked, result.result

    assert_equal original, [observed.to_h, exclusions.map(&:display_number)]
    refute exclusions.frozen?
  end

  # INV-008: fact and exclusion ordering never changes the assessment.
  def test_permutation_invariance
    observed_forward = issue(ident: "I_1", in_flight: [fact("open"), fact(nil), fact("merged")])
    observed_backward = issue(ident: "I_1", in_flight: [fact("merged"), fact(nil), fact("open")])
    exclusions_forward = [exclusion(ident: "I_1", number: nil), exclusion(ident: "I_2", number: 1)]
    exclusions_backward = exclusions_forward.reverse

    forward = Dan::Availability.evaluate(
      observed_forward, coverage: coverage(in_flight: :incomplete), exclusions: exclusions_forward
    )
    backward = Dan::Availability.evaluate(
      observed_backward, coverage: coverage(in_flight: :incomplete), exclusions: exclusions_backward
    )

    assert_equal forward.to_h, backward.to_h
    assert_equal ["caller_excluded_identity", "caller_excluded_display_number",
                  "active_in_flight", "in_flight_state_unknown",
                  "in_flight_coverage_incomplete"], forward.reasons
  end

  # Identity comparison canonicalizes valid UTF-8 bytes tagged with an
  # ASCII-compatible encoding (matching CanonicalJson retagging), so an
  # ASCII-8BIT exclusion matches its UTF-8 issue; invalid encodings never
  # match instead of raising a comparison error.
  def test_exclusion_match_canonicalizes_string_encodings
    observed = issue(ident: "I_あ", number: 1)
    binary = exclusion(ident: "I_あ".b)
    match = Dan::Availability.exclusion_match(observed, [binary])
    assert_equal true, match.by_identity

    invalid = exclusion(ident: "\xFF".b)
    refute Dan::Availability.exclusion_match(observed, [invalid]).by_identity

    malformed = Dan::Domain::IssueRef.new(identity: nil, display_number: nil)
    match = Dan::Availability.exclusion_match(observed, [malformed])
    assert_equal false, match.by_identity
    assert_equal false, match.by_number
  end

  # Caller contract violations raise instead of guessing.
  def test_type_violations_raise
    observed = issue(ident: "I_1")
    assert_raises(ArgumentError) { Dan::Availability.evaluate(observed, coverage: nil) }
    assert_raises(ArgumentError) do
      Dan::Availability.evaluate(observed, coverage: coverage, exclusions: ["I_1"])
    end
    assert_raises(ArgumentError) do
      Dan::Availability.evaluate(observed, coverage: coverage, policy: Object.new.freeze)
    end
    assert_raises(ArgumentError) do
      Dan::Availability.evaluate("not-an-issue", coverage: coverage)
    end

    # The exclusions container itself is a caller-contract input: a
    # non-Array value raises ArgumentError, never NoMethodError.
    [nil, "I_1", 7, { "I_1" => true }].each do |bad|
      assert_raises(ArgumentError, "exclusions #{bad.inspect}") do
        Dan::Availability.evaluate(observed, coverage: coverage, exclusions: bad)
      end
      assert_raises(ArgumentError, "exclusions #{bad.inspect}") do
        Dan::Availability.exclusion_match(observed, bad)
      end
    end

    # in_flight is the same class of caller-contract input: a non-Array
    # value or a non-InFlightFact element raises ArgumentError, never
    # NoMethodError mid-iteration.
    ["open", [nil], [Object.new.freeze], [{ "state" => "open" }]].each do |bad|
      bad_issue = issue(ident: "I_1", in_flight: bad)
      assert_raises(ArgumentError, "in_flight #{bad.inspect[0, 40]}") do
        Dan::Availability.evaluate(bad_issue, coverage: coverage)
      end
    end

    # policy.selectable_states is the same class of caller-contract
    # input: a non-Array value or a non-Symbol member raises
    # ArgumentError, never NoMethodError at selectable.include?.
    [nil, "open", { open: true }, [:open, "closed"], [Object.new.freeze]].each do |bad|
      bad_policy = Dan::Policy::AvailabilityPolicy.new(selectable_states: bad)
      assert_raises(ArgumentError, "selectable_states #{bad.inspect[0, 40]}") do
        Dan::Availability.evaluate(observed, coverage: coverage, policy: bad_policy)
      end
    end
  end

  # A malformed in_flight is the same contract violation — ArgumentError,
  # never a NoMethodError from facts.each/fact.state. nil means
  # unobserved and is not a violation.
  def test_non_array_in_flight_raises
    ["open", { "state" => "open" }, 7].each do |bad|
      assert_raises(ArgumentError) do
        Dan::Availability.evaluate(issue(ident: "I_1", in_flight: bad), coverage: coverage)
      end
    end
    assert_raises(ArgumentError) do
      Dan::Availability.evaluate(issue(ident: "I_1", in_flight: ["open"]), coverage: coverage)
    end
    unobserved = Dan::Availability.evaluate(issue(ident: "I_1", in_flight: nil), coverage: coverage)
    assert_equal :unknown, unobserved.result
  end

  # A non-Array exclusions container is the same contract violation —
  # ArgumentError, never a NoMethodError from .each.
  def test_non_array_exclusions_raise
    observed = issue(ident: "I_1")
    [nil, "I_1", 7, { "I_1" => true }].each do |bad|
      assert_raises(ArgumentError) do
        Dan::Availability.evaluate(observed, coverage: coverage, exclusions: bad)
      end
      assert_raises(ArgumentError) do
        Dan::Availability.exclusion_match(observed, bad)
      end
    end
  end
end
