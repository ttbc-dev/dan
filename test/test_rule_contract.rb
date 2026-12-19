# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestRuleContract < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, name)))
  end

  def decode(name)
    Dan::Domain::Loader.rule_message(fixture(name))
  end

  def test_request_decodes
    req = decode("rule-request.json")
    assert_instance_of Dan::Domain::RuleRequest, req
    assert_equal "req-0001", req.request_id
    assert_equal "custom/design-approved", req.rule.id
    assert_equal 2, req.rule.version
    assert_equal "I_kwDO_issue1", req.issue.identity.issue
    assert_equal({ "approvals" => ["alice", "bob"] }, req.facts)
    assert_predicate req.facts, :frozen?
  end

  def test_decoded_message_key_strings_are_frozen
    req = decode("rule-request.json")
    assert req.facts.keys.all?(&:frozen?)
    assert req.config.keys.all?(&:frozen?)
    res = decode("rule-response.json")
    assert res.evidence.keys.all?(&:frozen?)
  end

  def test_response_decodes_result_algebra
    res = decode("rule-response.json")
    assert_instance_of Dan::Domain::RuleResponse, res
    assert_equal :pass, res.result
    assert_equal "approvals_met", res.reason_code
    assert_equal ["alice", "bob"], res.evidence["approvals"]
  end

  def test_rejects_unknown_result
    error = assert_raises(Dan::Schema::Error) { decode("invalid/rule-unknown-result.json") }
    assert_includes error.message, "allowed values"
  end

  def test_rejects_unknown_key
    error = assert_raises(Dan::Schema::Error) { decode("invalid/rule-extra-key.json") }
    assert_includes error.message, "unknown key"
  end

  def test_rejects_wrong_message
    assert_raises(Dan::Schema::Error) { decode("invalid/rule-wrong-message.json") }
  end

  def test_rejects_oversized_evidence
    error = assert_raises(Dan::Schema::Error) { decode("invalid/rule-evidence-too-big.json") }
    assert error.violations.any? { |v| v.detail == 16 },
           "expected a bound-16 violation, got: #{error.message}"
  end

  def test_rejects_unknown_version
    doc = fixture("rule-response.json")
    doc["schema"] = "dan.rule/v9"
    assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.rule_message(doc) }
  end

  def test_response_is_immutable
    res = decode("rule-response.json")
    assert_raises(FrozenError) { res.evidence["approvals"] << "mallory" }
  end
end
