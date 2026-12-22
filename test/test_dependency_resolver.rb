# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestDependencyResolver < Minitest::Test
  FIXTURES = File.expand_path("fixtures/dependency", __dir__)

  def cases
    JSON.parse(File.read(File.join(FIXTURES, "graphs.json")))["cases"]
  end

  def decode_snapshot(entry)
    Dan::Domain::Loader.snapshot(entry)
  end

  def policy(completed_state_reasons)
    Dan::Policy::DependencyPolicy.new(
      strategies: [], completed_state_reasons: completed_state_reasons
    )
  end

  def resolver
    Dan::Dependency::Resolver
  end

  def outcome(result, ident)
    pair = result.find { |identity, _outcome| identity.issue == ident }
    refute_nil pair, "no outcome for #{ident}"
    pair.last
  end

  # Fixture cases: every graph shape and completion reason outcome.
  def test_fixture_cases
    cases.each do |entry|
      snapshot = decode_snapshot(entry["snapshot"])
      outcomes = resolver.resolve_all(snapshot)

      assert_equal snapshot.issues.map(&:identity).sort_by { |i| [i.repository.host, i.repository.repository, i.issue] },
                   outcomes.keys.sort_by { |i| [i.repository.host, i.repository.repository, i.issue] },
                   "outcomes must cover every observed issue in #{entry['name']}"

      entry["expected"].each do |ident, expected|
        actual = outcome(outcomes, ident)
        assert_equal expected["result"], actual.result.to_s,
                     "result mismatch for #{entry['name']} #{ident}"
        assert_equal expected["reasons"], actual.reasons,
                     "reasons mismatch for #{entry['name']} #{ident}"
        assert_equal expected["blockers"], actual.blockers.map(&:issue),
                     "blockers mismatch for #{entry['name']} #{ident}"
      end
    end
  end

  # INV-008: parity with the frozen Selection::Record fold under the
  # default completion policy. Applies to valid dan.snapshot/v1 fixtures
  # where every issue and resolved target is observed and in scope (the
  # record fold is only defined for validated snapshots).
  def test_record_fold_parity
    cases.each do |entry|
      snapshot = decode_snapshot(entry["snapshot"])
      observed = {}
      snapshot.issues.each { |issue| observed[issue.identity] = issue }
      cycle_members = Dan::Selection.unresolved_cycle_members(snapshot, observed)
      outcomes = resolver.resolve_all(snapshot)

      snapshot.issues.each do |issue|
        ident = issue.identity
        expected_result = Dan::Selection.dependency_aggregate(ident, snapshot, observed, cycle_members)
        expected_blockers = Dan::Selection.dependency_blockers(ident, snapshot, observed, cycle_members)
        actual = outcomes.fetch(ident)

        assert_equal expected_result, actual.result,
                     "record fold result mismatch for #{entry['name']} #{ident.issue}"
        assert_equal expected_blockers.sort_by { |b| [b.repository.host, b.repository.repository, b.issue] },
                     actual.blockers.sort_by { |b| [b.repository.host, b.repository.repository, b.issue] },
                     "record fold blockers mismatch for #{entry['name']} #{ident.issue}"
      end
    end
  end

  # INV-002: configured completed_state_reasons change completion
  # semantics; a reason outside the configured list is unknown unless it
  # is the frozen non-completion vocabulary.
  def test_custom_completed_state_reasons
    data = {
      "schema" => "dan.snapshot/v1",
      "observed_at" => "2026-12-19T00:00:00Z",
      "source" => { "adapter" => "github", "version" => "1" },
      "scope" => [{ "host" => "github.com", "repository" => "acme/widgets" }],
      "complete" => true,
      "issues" => [
        issue_data("I_a"),
        issue_data("I_dup", state: "closed", state_reason: "duplicate"),
        issue_data("I_done", state: "closed", state_reason: "completed")
      ],
      "dependencies" => [
        edge_data("I_a", "I_dup"),
        edge_data("I_a", "I_done")
      ],
      "coverage" => { "issues" => "complete", "dependencies" => "complete", "in_flight" => "complete" }
    }
    snapshot = Dan::Domain::Loader.snapshot(data)
    a = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets"),
      issue: "I_a"
    )

    # "duplicate" configured as complete: I_dup completes. The custom
    # list replaces the default, so I_done's "completed" reason is
    # neither configured complete nor the frozen non-completion
    # vocabulary → unknown_closure_reason.
    custom = resolver.resolve(a, snapshot, policy(["duplicate"]))
    assert_equal :unknown, custom.result
    assert_equal ["unknown_closure_reason"], custom.reasons
    assert_empty custom.blockers

    # Default policy: duplicate blocks, completed is complete.
    default = resolver.resolve(a, snapshot)
    assert_equal :blocked, default.result
    assert_equal ["incomplete_prerequisite"], default.reasons
    assert_equal ["I_dup"], default.blockers.map(&:issue)
  end

  # INV-005: unobserved or out-of-scope target identities stay UNKNOWN
  # and never become blockers.
  def test_scope_boundaries
    data = {
      "schema" => "dan.snapshot/v1",
      "observed_at" => "2026-12-19T00:00:00Z",
      "source" => { "adapter" => "github", "version" => "1" },
      "scope" => [
        { "host" => "github.com", "repository" => "acme/widgets" },
        { "host" => "github.com", "repository" => "acme/parts" }
      ],
      "complete" => true,
      "issues" => [
        issue_data("I_a"),
        issue_data("I_b", state: "closed", state_reason: "completed")
      ],
      "dependencies" => [edge_data("I_a", "I_b")],
      "coverage" => { "issues" => "complete", "dependencies" => "complete", "in_flight" => "complete" }
    }
    snapshot = Dan::Domain::Loader.snapshot(data)
    a = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets"),
      issue: "I_a"
    )

    # An identity whose repository is outside the snapshot scope is not a
    # resolvable target even when the number matches an in-scope issue.
    out_of_scope = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(host: "github.com", repository: "ghost/private"),
      issue: "I_b"
    )
    edge = Dan::Domain::DependencyEdge.new(
      source: a, target: out_of_scope, target_ref: nil, origin: "github_native"
    )
    hand_snapshot = Dan::Domain::Snapshot.new(
      observed_at: snapshot.observed_at, source: snapshot.source, scope: snapshot.scope,
      complete: snapshot.complete, issues: snapshot.issues,
      dependencies: [edge], coverage: snapshot.coverage
    )
    result = resolver.resolve(a, hand_snapshot)
    assert_equal :unknown, result.result
    assert_equal ["out_of_scope_target"], result.reasons
    assert_empty result.blockers

    # A target identity not present in observed issues is likewise
    # out-of-scope evidence, never a blocker.
    unobserved = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets"),
      issue: "I_missing"
    )
    edge2 = Dan::Domain::DependencyEdge.new(
      source: a, target: unobserved, target_ref: nil, origin: "github_native"
    )
    hand_snapshot2 = Dan::Domain::Snapshot.new(
      observed_at: snapshot.observed_at, source: snapshot.source, scope: snapshot.scope,
      complete: snapshot.complete, issues: snapshot.issues,
      dependencies: [edge2], coverage: snapshot.coverage
    )
    result2 = resolver.resolve(a, hand_snapshot2)
    assert_equal :unknown, result2.result
    assert_equal ["out_of_scope_target"], result2.reasons
    assert_empty result2.blockers
  end

  # INV-006: identical inputs in any order yield identical outcomes.
  def test_permutation_invariance
    entry = cases.find { |c| c["name"] == "closed-reasons-mixed" }
    data = JSON.parse(JSON.generate(entry["snapshot"]))
    shuffled = JSON.parse(JSON.generate(entry["snapshot"]))
    shuffled["issues"] = shuffled["issues"].reverse
    shuffled["dependencies"] = shuffled["dependencies"].reverse

    forward = resolver.resolve_all(decode_snapshot(data))
    backward = resolver.resolve_all(decode_snapshot(shuffled))

    assert_equal forward.length, backward.length
    forward.each do |ident, result|
      assert_equal result.to_h, backward.fetch(ident).to_h
    end
  end

  # FIND-001: scope checks precede cycle membership — a target that is
  # not an observed in-scope issue is out_of_scope_target UNKNOWN even
  # when its identity takes part in a cyclic subgraph, and never a
  # blocker.
  def test_cycle_through_unobserved_target
    scope = [Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets")]
    x = Dan::Domain::IssueIdentity.new(repository: scope.first, issue: "I_x")
    z = Dan::Domain::IssueIdentity.new(repository: scope.first, issue: "I_z")
    unobserved = Dan::Domain::IssueIdentity.new(repository: scope.first, issue: "I_t")
    issues = [issue_value("I_x"), issue_value("I_z")]
    edges = [
      Dan::Domain::DependencyEdge.new(source: x, target: unobserved, target_ref: nil, origin: "github_native"),
      Dan::Domain::DependencyEdge.new(source: unobserved, target: z, target_ref: nil, origin: "github_native"),
      Dan::Domain::DependencyEdge.new(source: z, target: unobserved, target_ref: nil, origin: "github_native")
    ]
    snapshot = Dan::Domain::Snapshot.new(
      observed_at: "2026-12-19T00:00:00Z",
      source: Dan::Domain::SourceInfo.new(adapter: "github", version: "1"),
      scope: scope, complete: true, issues: issues, dependencies: edges,
      coverage: Dan::Domain::Coverage.new(issues: :complete, dependencies: :complete, in_flight: :complete)
    )

    x_outcome = resolver.resolve(x, snapshot)
    assert_equal :unknown, x_outcome.result
    assert_equal ["out_of_scope_target"], x_outcome.reasons
    assert_empty x_outcome.blockers

    z_outcome = resolver.resolve(z, snapshot)
    assert_equal :unknown, z_outcome.result
    assert_equal ["out_of_scope_target"], z_outcome.reasons
    assert_empty z_outcome.blockers
  end

  # INV-019: an unobserved or out-of-scope identity is not a node in the
  # cycle graph — a cycle that exists only through one must not mark an
  # observed in-scope issue as a cycle member. Its dependents then see
  # the issue's own incompleteness (incomplete_prerequisite), never
  # cyclic_prerequisite.
  def test_cycle_via_unobserved_identity_is_not_a_cycle
    scope = [Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets")]
    dependent = Dan::Domain::IssueIdentity.new(repository: scope.first, issue: "I_d")
    member = Dan::Domain::IssueIdentity.new(repository: scope.first, issue: "I_a")
    ghost = Dan::Domain::IssueIdentity.new(repository: scope.first, issue: "I_g")
    issues = [issue_value("I_d"), issue_value("I_a")]
    edges = [
      Dan::Domain::DependencyEdge.new(source: dependent, target: member, target_ref: nil, origin: "github_native"),
      Dan::Domain::DependencyEdge.new(source: member, target: ghost, target_ref: nil, origin: "github_native"),
      Dan::Domain::DependencyEdge.new(source: ghost, target: member, target_ref: nil, origin: "github_native")
    ]
    snapshot = Dan::Domain::Snapshot.new(
      observed_at: "2026-12-19T00:00:00Z",
      source: Dan::Domain::SourceInfo.new(adapter: "github", version: "1"),
      scope: scope, complete: true, issues: issues, dependencies: edges,
      coverage: Dan::Domain::Coverage.new(issues: :complete, dependencies: :complete, in_flight: :complete)
    )

    outcomes = resolver.resolve_all(snapshot)
    d_outcome = outcome(outcomes, "I_d")
    assert_equal :blocked, d_outcome.result
    assert_equal ["incomplete_prerequisite"], d_outcome.reasons
    assert_equal ["I_a"], d_outcome.blockers.map(&:issue)
  end

  def test_cycle_via_out_of_scope_identity_is_not_a_cycle
    scope = [Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets")]
    other_repo = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/other")
    dependent = Dan::Domain::IssueIdentity.new(repository: scope.first, issue: "I_d")
    member = Dan::Domain::IssueIdentity.new(repository: scope.first, issue: "I_a")
    ghost = Dan::Domain::IssueIdentity.new(repository: other_repo, issue: "I_g")
    ghost_issue = issue_value("I_g").with(
      ref: Dan::Domain::IssueRef.new(identity: ghost, display_number: 9)
    )
    issues = [issue_value("I_d"), issue_value("I_a"), ghost_issue]
    edges = [
      Dan::Domain::DependencyEdge.new(source: dependent, target: member, target_ref: nil, origin: "github_native"),
      Dan::Domain::DependencyEdge.new(source: member, target: ghost, target_ref: nil, origin: "github_native"),
      Dan::Domain::DependencyEdge.new(source: ghost, target: member, target_ref: nil, origin: "github_native")
    ]
    snapshot = Dan::Domain::Snapshot.new(
      observed_at: "2026-12-19T00:00:00Z",
      source: Dan::Domain::SourceInfo.new(adapter: "github", version: "1"),
      scope: scope, complete: true, issues: issues, dependencies: edges,
      coverage: Dan::Domain::Coverage.new(issues: :complete, dependencies: :complete, in_flight: :complete)
    )

    outcomes = resolver.resolve_all(snapshot)
    d_outcome = outcome(outcomes, "I_d")
    assert_equal :blocked, d_outcome.result
    assert_equal ["incomplete_prerequisite"], d_outcome.reasons
    assert_equal ["I_a"], d_outcome.blockers.map(&:issue)
  end

  # FIND-003: resolve on an unobserved identity fails closed to UNKNOWN
  # (unobserved_issue) even without edges — never :resolved.
  def test_resolve_unobserved_identity_is_unknown
    snapshot = decode_snapshot(cases.first["snapshot"])
    unobserved = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets"),
      issue: "I_not_observed"
    )
    result = resolver.resolve(unobserved, snapshot)

    assert_equal :unknown, result.result
    assert_equal ["unobserved_issue"], result.reasons
    assert_empty result.blockers
  end

  # INV-007: inputs are never mutated or frozen.
  def test_input_immutability
    scope = [Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets")]
    ident = Dan::Domain::IssueIdentity.new(repository: scope.first, issue: "I_a")
    issues = [issue_value("I_a")]
    edges = []
    snapshot = Dan::Domain::Snapshot.new(
      observed_at: "2026-12-19T00:00:00Z",
      source: Dan::Domain::SourceInfo.new(adapter: "github", version: "1"),
      scope: scope, complete: true, issues: issues, dependencies: edges,
      coverage: Dan::Domain::Coverage.new(issues: :complete, dependencies: :complete, in_flight: :complete)
    )
    reasons = ["completed"]
    pol = Dan::Policy::DependencyPolicy.new(strategies: [], completed_state_reasons: reasons)

    first = resolver.resolve_all(snapshot, pol)
    second = resolver.resolve_all(snapshot, pol)
    assert_equal :resolved, first.fetch(ident).result
    assert_equal first.length, second.length
    first.each { |key, result| assert_equal result.to_h, second.fetch(key).to_h }
    refute issues.frozen?
    refute edges.frozen?
    refute reasons.frozen?
    refute pol.completed_state_reasons.frozen?
  end

  # Caller contract violations raise instead of guessing.
  def test_type_violations_raise
    snapshot = decode_snapshot(cases.first["snapshot"])
    assert_raises(ArgumentError) { resolver.resolve_all("not-a-snapshot") }
    assert_raises(ArgumentError) { resolver.resolve_all(snapshot, "not-a-policy") }
    assert_raises(ArgumentError) { resolver.resolve("not-an-identity", snapshot) }
  end

  # INV-009: blockers are unique, sorted by scoped identity, and unknown
  # targets are never blockers.
  def test_blocker_evidence
    entry = cases.find { |c| c["name"] == "closed-reasons-mixed" }
    snapshot = decode_snapshot(entry["snapshot"])
    outcomes = resolver.resolve_all(snapshot)
    a = outcome(outcomes, "I_a")

    assert_equal ["I_b", "I_c", "I_g"], a.blockers.map(&:issue)
    assert_equal a.blockers.map(&:issue).uniq, a.blockers.map(&:issue)
    refute_includes a.reasons, "cyclic_prerequisite"
  end

  def issue_data(ident, state: "open", state_reason: nil)
    {
      "repository" => { "host" => "github.com", "repository" => "acme/widgets" },
      "issue" => ident, "display_number" => 1,
      "revision" => "rev-" + ident, "content_digest" => "a" * 64,
      "title" => ident, "body" => "b", "labels" => [], "milestone" => nil,
      "state" => state, "state_reason" => state_reason,
      "created_at" => "2026-12-01T00:00:00Z", "updated_at" => "2026-12-01T00:00:00Z",
      "in_flight" => []
    }
  end

  def issue_value(ident, state: :open, state_reason: nil)
    repo = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets")
    Dan::Domain::Issue.new(
      ref: Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(repository: repo, issue: ident),
        display_number: 1
      ),
      revision: "rev-" + ident, content_digest: "a" * 64, title: ident, body: "b",
      labels: [], milestone: nil, state: state, state_reason: state_reason,
      created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z",
      in_flight: []
    )
  end

  def edge_data(source, target)
    {
      "source" => { "repository" => { "host" => "github.com", "repository" => "acme/widgets" }, "issue" => source },
      "target" => { "repository" => { "host" => "github.com", "repository" => "acme/widgets" }, "issue" => target },
      "target_ref" => nil,
      "origin" => "github_native"
    }
  end
end
