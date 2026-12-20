# frozen_string_literal: true

require_relative "test_helper"

class TestPolicyCondition < Minitest::Test
  REPO = { "host" => "github.com", "repository" => "opaque-repo-a" }.freeze

  def issue(labels: ["type:bug"], milestone: "v0.5", issue_id: "I_kwDO_1")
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
      content_digest: nil,
      title: "t", body: "b", labels: labels, milestone: milestone,
      state: :open, state_reason: nil,
      created_at: nil, updated_at: nil, in_flight: nil
    )
  end

  def evaluate(node, target = issue)
    Dan::Policy::Condition.evaluate(node, target)
  end

  def test_label_leaf
    assert_equal :match, evaluate({ "label" => "type:bug" })
    assert_equal :no_match, evaluate({ "label" => "type:feature" })
  end

  def test_label_leaf_unknown_when_labels_unobserved
    assert_equal :unknown, evaluate({ "label" => "type:bug" }, issue(labels: nil))
    assert_equal :no_match, evaluate({ "label" => "type:bug" }, issue(labels: []))
  end

  def test_milestone_leaf
    assert_equal :match, evaluate({ "milestone" => "v0.5" })
    assert_equal :no_match, evaluate({ "milestone" => "v0.6" })
    # An absent milestone is observed-absent, not unknown.
    assert_equal :no_match, evaluate({ "milestone" => "v0.5" }, issue(milestone: nil))
  end

  def test_issue_leaf_uses_scoped_identity_not_display_number
    node = { "issue" => { "repository" => REPO, "issue" => "I_kwDO_1" } }
    assert_equal :match, evaluate(node)
    assert_equal :match, evaluate(node, issue(issue_id: "I_kwDO_1"))
    other_repo = { "issue" => { "repository" => { "host" => "github.com", "repository" => "other" }, "issue" => "I_kwDO_1" } }
    assert_equal :no_match, evaluate(other_repo)
  end

  def test_all_is_kleene_conjunction
    assert_equal :match, evaluate({ "all" => [] })
    assert_equal :match, evaluate({ "all" => [{ "label" => "type:bug" }, { "milestone" => "v0.5" }] })
    assert_equal :no_match, evaluate({ "all" => [{ "label" => "type:bug" }, { "milestone" => "v9" }] })
    # Unknown propagates unless a definite no_match decides.
    assert_equal :unknown, evaluate(
      { "all" => [{ "label" => "type:bug" }, { "label" => "x" }] },
      issue(labels: nil)
    )
    assert_equal :no_match, evaluate(
      { "all" => [{ "milestone" => "v9" }, { "label" => "x" }] },
      issue(labels: nil)
    )
  end

  def test_any_is_kleene_disjunction
    assert_equal :no_match, evaluate({ "any" => [] })
    assert_equal :match, evaluate({ "any" => [{ "label" => "nope" }, { "label" => "type:bug" }] })
    assert_equal :no_match, evaluate({ "any" => [{ "label" => "nope" }, { "milestone" => "v9" }] })
    assert_equal :unknown, evaluate(
      { "any" => [{ "label" => "nope" }, { "label" => "type:bug" }] },
      issue(labels: nil)
    )
  end

  def test_not_inverts_preserving_unknown
    assert_equal :no_match, evaluate({ "not" => { "label" => "type:bug" } })
    assert_equal :match, evaluate({ "not" => { "label" => "nope" } })
    assert_equal :unknown, evaluate({ "not" => { "label" => "x" } }, issue(labels: nil))
  end

  def test_nested_conditions
    node = {
      "all" => [
        { "any" => [{ "label" => "type:bug" }, { "label" => "severity:critical" }] },
        { "not" => { "milestone" => "v9" } }
      ]
    }
    assert_equal :match, evaluate(node)
    assert_equal :no_match, evaluate(node, issue(milestone: "v9"))
  end
end
