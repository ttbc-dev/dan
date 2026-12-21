# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestSnapshotLoader < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, name)))
  end

  def decode(name)
    Dan::Domain::Loader.snapshot(fixture(name))
  end

  def test_complete_fixture_decodes_all_facts
    snap = decode("snapshot-complete.json")
    assert_equal true, snap.complete
    assert_equal 3, snap.issues.size
    assert_equal 1, snap.dependencies.size

    first = snap.issues.first
    assert_equal "github.com", first.identity.repository.host
    assert_equal "opaque-repo-a", first.identity.repository.repository
    assert_equal "I_kwDO_issue1", first.identity.issue
    assert_equal 11, first.display_number
    assert_equal "rev-1001", first.revision
    assert_predicate first, :proposal_bound?
    assert_equal :open, first.state
    assert_equal %w[type:feature priority:high], first.labels
    assert_empty first.missing_facts

    edge = snap.dependencies.first
    assert_predicate edge, :resolvable?
    assert_equal "I_kwDO_issue2", edge.target.issue
  end

  def test_missing_facts_load_as_unknown_not_dropped
    snap = decode("snapshot-missing-facts.json")
    assert_equal false, snap.complete
    assert_equal :incomplete, snap.coverage.issues
    assert_equal :unknown, snap.coverage.dependencies

    sparse, partial = snap.issues
    refute_predicate sparse, :proposal_bound?
    assert_includes sparse.missing_facts, :revision
    assert_includes sparse.missing_facts, :content_digest
    assert_includes sparse.missing_facts, :state
    refute_includes sparse.missing_facts, :milestone

    assert_predicate partial, :proposal_bound?
    assert_equal [:body, :in_flight, :updated_at], partial.missing_facts.sort

    edge = snap.dependencies.first
    refute_predicate edge, :resolvable?
    assert_equal "other-owner/other-repo#55", edge.target_ref
  end

  def test_rejects_noncanonical_content_digest
    # content_digest binds issue content by the canonical s1-issue-v1
    # digest — an arbitrary string is not a valid source binding.
    data = fixture("snapshot-complete.json")
    data["issues"][0]["content_digest"] = "x"
    assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.snapshot(data) }
  end

  def test_rejects_unbounded_timestamp_fraction
    # The dateTime def bounds fractional seconds; an arbitrarily long
    # fraction is not a bounded string.
    data = fixture("snapshot-complete.json")
    data["issues"][0]["updated_at"] = "2026-12-01T00:00:00.#{"1" * 20}Z"
    assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.snapshot(data) }
  end

  def test_rejects_resolved_dependency_target_not_observed
    data = fixture("snapshot-complete.json")
    data["dependencies"][0]["target"]["issue"] = "I_kwDO_unseen"
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.snapshot(data) }
    assert_includes error.message, "not an observed issue"
  end

  def test_missing_facts_marks_closed_issue_without_reason
    data = fixture("snapshot-complete.json")
    closed = data["issues"].find { |i| i["state"] == "closed" }
    closed["state_reason"] = nil
    snap = Dan::Domain::Loader.snapshot(data)

    assert_includes snap.issues.find { |i| i.state == :closed }.missing_facts, :state_reason
    refute_includes snap.issues.find { |i| i.state == :open }.missing_facts, :state_reason
  end

  def test_missing_facts_preserve_null_semantics
    sparse, partial = decode("snapshot-missing-facts.json").issues
    assert_nil sparse.labels
    assert_equal [], partial.labels
    refute_equal sparse.labels, partial.labels
    assert_nil sparse.state
    refute_equal false, sparse.state
  end

  def test_display_number_never_defines_identity
    snap = decode("snapshot-identical-display-numbers.json")
    assert_equal 2, snap.issues.size

    a, b = snap.issues
    assert_equal 42, a.display_number
    assert_equal 42, b.display_number
    refute_equal a.identity, b.identity
    refute_equal a.ref, b.ref

    repo = Dan::Domain::RepositoryRef.new(host: "h", repository: "r")
    ref_a = Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(repository: repo, issue: "i"),
      display_number: 1
    )
    ref_b = Dan::Domain::IssueRef.new(
      identity: Dan::Domain::IssueIdentity.new(repository: repo, issue: "i"),
      display_number: 99
    )
    assert_equal ref_a, ref_b
    assert_equal ref_a.hash, ref_b.hash
  end

  def test_loaded_values_are_immutable
    snap = decode("snapshot-complete.json")
    issue = snap.issues.first
    assert_raises(FrozenError) { issue.labels << "x" }
    assert_raises(FrozenError) { snap.issues << issue }
    assert_raises(FrozenError) { snap.scope << snap.scope.first }
    assert_raises(FrozenError) { issue.title << "mutated" }
    assert_predicate snap, :frozen?
    assert_predicate issue, :frozen?
  end

  def test_rejects_unknown_version
    error = assert_raises(Dan::Schema::Error) { decode("invalid/snapshot-unknown-version.json") }
    assert_includes error.message, "expected constant"
  end

  def test_rejects_invalid_fixtures
    names = Dir[File.join(FIXTURES, "invalid", "snapshot-*.json")].map { |p| File.basename(p) }
    refute_empty names
    names.each do |name|
      assert_raises(Dan::Schema::Error, "#{name} was not rejected") do
        decode("invalid/#{name}")
      end
    end
  end

  def test_rejects_out_of_scope_target
    error = assert_raises(Dan::Schema::Error) { decode("invalid/snapshot-out-of-scope-target.json") }
    assert_includes error.message, "outside declared scope"
  end

  def test_rejects_out_of_scope_issue
    error = assert_raises(Dan::Schema::Error) { decode("invalid/snapshot-out-of-scope-issue.json") }
    assert_includes error.message, "outside declared scope"
  end

  def test_rejects_duplicate_identity
    error = assert_raises(Dan::Schema::Error) { decode("invalid/snapshot-duplicate-identity.json") }
    assert_includes error.message, "duplicate scoped identity"
  end

  def test_complete_requires_complete_coverage
    error = assert_raises(Dan::Schema::Error) { decode("invalid/snapshot-inconsistent-complete.json") }
    assert_includes error.message, "complete: true"
  end

  def test_rejects_complete_false_with_all_coverage_complete
    # The flag and the aspect marks must agree in both directions:
    # complete: false alongside all-complete coverage is contradictory
    # input, not a validly partial observation.
    data = fixture("snapshot-complete.json")
    data["complete"] = false
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.snapshot(data) }
    assert_includes error.message, "complete: false"
  end

  def test_complete_false_partial_observation_loads
    snap = decode("snapshot-missing-facts.json")
    assert_equal false, snap.complete
  end

  def test_digest_is_stable_and_semantic
    snap_a = decode("snapshot-complete.json")
    doc = fixture("snapshot-complete.json")
    doc["observed_at"] = "2030-01-01T00:00:00Z"
    snap_b = Dan::Domain::Loader.snapshot(doc)

    assert_equal snap_a.digest, snap_b.digest
    assert_equal 64, snap_a.digest.length
  end

  # Golden digests: the observedIssue wire projection has one source
  # (Issue#to_h), so these pinned digests guard the semantic snapshot
  # digest against any projection drift (INV-010).
  def test_digest_matches_pinned_golden
    pinned = {
      "snapshot-complete.json" => "96d068a3d9e7ed8179a658a0742bfee9274eb401191995e56df4e45eac0a7405",
      "snapshot-minimal.json" => "74f6b91fe95d2ad970bb75585ef33803c35ae2ca52c47b9f8880258aa3b76a01",
      "snapshot-missing-facts.json" => "5d69b5f2e11ca56d790627cd9d5e60935d36e94fd004ea50e6e2bf26ef9b570a"
    }
    pinned.each do |name, digest|
      assert_equal digest, decode(name).digest, "snapshot digest drifted for #{name}"
    end
  end
end
