# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestSelectionRecord < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, name)))
  end

  def decode(name)
    Dan::Domain::Loader.record(fixture(name))
  end

  def test_record_decodes_and_verifies_digest
    rec = decode("selection-record.json")
    assert_equal "dan", rec.selector.id
    assert_equal :profile, rec.policy.origins.filter
    assert_instance_of Dan::Domain::Snapshot, rec.snapshot.payload
    assert_equal rec.compute_digest, rec.digest
    assert_equal rec.snapshot.payload.digest, rec.snapshot.digest
  end

  def test_record_retains_unselected_outcomes
    rec = decode("selection-record.json")
    assert_equal 2, rec.evaluations.size
    assert_equal 1, rec.candidates.size

    unselected = rec.evaluations.find { |e| !e.selected }
    refute_nil unselected
    assert_equal :not_ready, unselected.readiness.outcome
    assert_equal :unknown, unselected.dependency.result
    assert_includes unselected.dependency.reasons, "dependency_coverage_incomplete"
    assert_equal :fail, unselected.readiness.rules.first.result
    assert_equal "section_missing", unselected.readiness.rules.first.reason_code
  end

  def test_record_round_trips_through_wire_shape
    rec = decode("selection-record.json")
    reloaded = Dan::Domain::Loader.record(rec.to_h)
    assert_equal rec, reloaded
  end

  def test_rejects_invalid_fixtures
    names = Dir[File.join(FIXTURES, "invalid", "record-*.json")].map { |p| File.basename(p) }
    refute_empty names
    names.each do |name|
      assert_raises(Dan::Schema::Error, "#{name} was not rejected") do
        decode("invalid/#{name}")
      end
    end
  end

  def test_rejects_unselected_candidate_membership
    error = assert_raises(Dan::Schema::Error) do
      decode("invalid/record-candidate-not-selected.json")
    end
    assert_includes error.message, "not a selected evaluation"
  end

  def test_rejects_snapshot_binding_without_replay_artifact
    data = fixture("selection-record.json")
    data["snapshot"]["ref"] = nil
    data["snapshot"]["payload"] = nil
    assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_raises(Dan::Schema::Error) { Dan::Selection.decode_record(data) }
  end

  def test_candidates_must_match_selected_evaluations_in_order
    data = fixture("selection-record.json")
    second_ref = data["evaluations"][1]["issue"]
    data["evaluations"][1]["selected"] = true
    data["evaluations"][1]["priority"]["tier"] = 1

    in_order = Marshal.load(Marshal.dump(data))
    in_order["candidates"] = [in_order["candidates"][0], second_ref.merge("tier" => 1)]
    in_order["digest"] = semantic_digest(in_order)
    assert_equal 2, Dan::Domain::Loader.record(in_order).candidates.size

    reordered = Marshal.load(Marshal.dump(data))
    reordered["candidates"] = [second_ref.merge("tier" => 0), reordered["candidates"][0]]
    reordered["digest"] = semantic_digest(reordered)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(reordered) }
    assert_includes error.message, "in order"

    duplicated = Marshal.load(Marshal.dump(data))
    duplicated["candidates"] = [duplicated["candidates"][0], duplicated["candidates"][0]]
    duplicated["digest"] = semantic_digest(duplicated)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(duplicated) }
    assert_includes error.message, "in order"
  end

  def test_rejects_identities_outside_declared_scope
    data = fixture("selection-record.json")
    data["evaluations"][0]["issue"]["repository"]["repository"] = "other-repo"
    data["candidates"][0]["repository"]["repository"] = "other-repo"
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "outside declared scope"

    data = fixture("selection-record.json")
    data["evaluations"][0]["dependency"]["blockers"] = [
      { "repository" => { "host" => "github.com", "repository" => "other-repo" }, "issue" => "I_kwDO_b1" }
    ]
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "outside declared scope"
  end

  def test_rejects_candidate_metadata_mismatch
    data = fixture("selection-record.json")
    data["candidates"][0]["display_number"] = 999
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "in order"

    data = fixture("selection-record.json")
    data["candidates"][0]["tier"] = 7
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "in order"
  end

  def test_operational_envelope_is_separate_from_digest
    rec = decode("selection-record.json")
    refute rec.semantic_h.key?("operational")
    refute rec.semantic_h["snapshot"].key?("payload")
    assert_equal "macos-arm64/cruby-4.0.10", rec.operational.environment
  end

  def test_record_is_immutable
    rec = decode("selection-record.json")
    assert_raises(FrozenError) { rec.evaluations << nil }
    assert_raises(FrozenError) { rec.policy.effective["filter"] = {} }
  end

  # Digest over the semantic document the same way Record#semantic_h
  # shapes it, so a mutated wire document carries a valid digest.
  def semantic_digest(data)
    doc = data.reject { |key, _| key == "digest" || key == "operational" }
    doc["snapshot"] = doc["snapshot"].reject { |key, _| key == "payload" }
    Dan::Schema::CanonicalJson.digest(Dan::Selection::Record.digest_prefix, doc)
  end
end
