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

  def test_record_retains_replay_inputs
    rec = decode("selection-record.json")
    assert_empty rec.exclusions
    assert_equal 1, rec.strategies.size
    strategy = rec.strategies.first
    assert_equal "markdown-section", strategy.id
    assert_equal 1, strategy.version
    assert_equal({ "section" => "Dependencies" }, strategy.effective)
    assert_equal(
      { "section" => "Acceptance Criteria" },
      rec.evaluations.first.readiness.rules.first.config
    )
  end

  def test_rejects_record_missing_replay_inputs
    %w[exclusions strategies].each do |key|
      data = fixture("selection-record.json")
      data.delete(key)
      data["digest"] = semantic_digest(data)
      error = assert_raises(Dan::Schema::Error, "#{key} removal was not rejected") do
        Dan::Domain::Loader.record(data)
      end
      assert_includes error.message, "missing required key"
    end

    data = fixture("selection-record.json")
    data["evaluations"][0]["readiness"]["rules"][0].delete("config")
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "missing required key"
  end

  def test_rejects_unknown_top_level_key
    data = fixture("selection-record.json")
    data["debug"] = {}
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "unknown key"
  end

  def test_rejects_unblocked_excluded_issue
    # An exclusion by scoped identity must surface as BLOCKED —
    # excluded_sources always block regardless of rank (spec section 8).
    data = fixture("selection-record.json")
    data["exclusions"] = [
      { "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
        "issue" => "I_kwDO_sel2", "display_number" => nil }
    ]
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "caller exclusion"

    # A matching non-null display_number within the same scoped
    # repository is the other protocol match form.
    data = fixture("selection-record.json")
    data["exclusions"] = [
      { "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
        "issue" => "I_kwDO_other", "display_number" => 22 }
    ]
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "caller exclusion"
  end

  def test_accepts_blocked_excluded_issue
    data = fixture("selection-record.json")
    data["exclusions"] = [
      { "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
        "issue" => "I_kwDO_sel2", "display_number" => nil }
    ]
    data["evaluations"][1]["availability"]["result"] = "BLOCKED"
    data["evaluations"][1]["availability"]["reasons"] = ["caller_exclusion"]
    data["digest"] = semantic_digest(data)
    rec = Dan::Domain::Loader.record(data)
    assert_equal :blocked, rec.evaluations[1].availability.result
  end

  def test_rejects_exclusion_outside_declared_scope
    data = fixture("selection-record.json")
    data["exclusions"] = [
      { "repository" => { "host" => "github.com", "repository" => "other-repo" },
        "issue" => "I_kwDO_x", "display_number" => nil }
    ]
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "outside declared scope"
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

  def test_rejects_record_digest_mismatch_at_digest_check
    # The fixture is a fully consistent record whose only defect is a
    # wrong digest — it must fail at the digest comparison itself, not
    # at some earlier check that would leave digest verification
    # unexercised.
    error = assert_raises(Dan::Schema::Error) do
      decode("invalid/record-digest-mismatch.json")
    end
    assert_includes error.message, "digest does not match semantic record content"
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
    second_ref = select_issue(data, 1, 1)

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

  def test_rejects_unselectable_selected_outcome
    data = fixture("selection-record.json")
    data["evaluations"][0]["scope"]["result"] = "INELIGIBLE"
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "not selectable"

    data = fixture("selection-record.json")
    data["evaluations"][0]["readiness"]["outcome"] = "NOT_READY"
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "not selectable"
  end

  def test_rejects_payload_scope_or_coverage_mismatch
    data = fixture("selection-record.json")
    data["snapshot"]["payload"]["scope"][0]["repository"] = "other-repo"
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "scope"

    data = fixture("selection-record.json")
    data["snapshot"]["payload"]["coverage"]["issues"] = "unknown"
    data["snapshot"]["payload"]["complete"] = false
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "payload coverage"
  end

  def test_rejects_evaluation_of_unobserved_issue
    data = fixture("selection-record.json")
    data["snapshot"]["payload"]["issues"].delete_if { |i| i["issue"] == "I_kwDO_sel2" }
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "not an observed issue"
  end

  def test_rejects_selected_issue_without_retained_source_binding
    data = fixture("selection-record.json")
    sel1 = data["snapshot"]["payload"]["issues"].find { |i| i["issue"] == "I_kwDO_sel1" }
    sel1["revision"] = nil
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "revision/content_digest"
  end

  def test_rejects_readiness_outcome_inconsistent_with_rules
    data = fixture("selection-record.json")
    data["evaluations"][1]["readiness"]["outcome"] = "READY"
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "rule results"

    data = fixture("selection-record.json")
    data["evaluations"][1]["readiness"]["outcome"] = "UNKNOWN"
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "rule results"
  end

  def test_rejects_display_number_inconsistent_with_observation
    data = fixture("selection-record.json")
    data["evaluations"][0]["issue"]["display_number"] = 999
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "display_number"
  end

  def test_rejects_ready_with_zero_applicable_rules
    data = fixture("selection-record.json")
    data["evaluations"][1]["readiness"]["outcome"] = "READY"
    data["evaluations"][1]["readiness"]["rules"] = [
      {
        "rule_id" => "builtin/non_empty_section", "rule_version" => 1,
        "applicability" => "NOT_APPLICABLE", "result" => "SKIP",
        "reason_code" => "label_absent", "evidence" => nil, "config" => {}
      }
    ]
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "rule results"

    data = fixture("selection-record.json")
    data["evaluations"][1]["readiness"]["outcome"] = "READY"
    data["evaluations"][1]["readiness"]["rules"] = []
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "rule results"
  end

  def test_rejects_resolved_dependency_with_known_blockers
    data = fixture("selection-record.json")
    data["evaluations"][0]["dependency"]["blockers"] = [
      { "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
        "issue" => "I_kwDO_sel2" }
    ]
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "known blockers"
  end

  def test_rejects_dependency_result_contradicted_by_observed_edges
    data = fixture("selection-record.json")
    payload = data["snapshot"]["payload"]
    # A RESOLVED claim for sel1 cannot stand while a retained edge shows
    # an incomplete prerequisite (spec section 8).
    payload["dependencies"] << {
      "source" => { "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
                    "issue" => "I_kwDO_sel1" },
      "target" => { "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
                    "issue" => "I_kwDO_sel2" },
      "target_ref" => nil,
      "origin" => "github_native"
    }
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "observed edges"

    # Removing sel2's unresolvable edge leaves nothing UNKNOWN in its
    # observation, so the recorded UNKNOWN cannot stand either.
    data = fixture("selection-record.json")
    data["snapshot"]["payload"]["dependencies"].delete_if do |e|
      e["source"]["issue"] == "I_kwDO_sel2"
    end
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "observed edges"
  end

  def test_rejects_availability_contradicted_by_observed_state
    # An open in-flight fact makes sel1's AVAILABLE claim inconsistent
    # (spec section 8: known active PR/in-flight is BLOCKED).
    data = fixture("selection-record.json")
    sel1 = data["snapshot"]["payload"]["issues"].find { |i| i["issue"] == "I_kwDO_sel1" }
    sel1["in_flight"] = [{ "kind" => "pull_request", "ref" => "PR_x", "state" => "open" }]
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "observed state"

    # A closed issue cannot claim AVAILABLE.
    data = fixture("selection-record.json")
    sel1 = data["snapshot"]["payload"]["issues"].find { |i| i["issue"] == "I_kwDO_sel1" }
    sel1["state"] = "closed"
    sel1["state_reason"] = "completed"
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "observed state"

    # Incomplete in_flight coverage downgrades availability to UNKNOWN.
    # No issue can be selected under incomplete coverage, so sel1 is
    # deselected to keep the record reaching the availability fold.
    data = fixture("selection-record.json")
    data["snapshot"]["payload"]["coverage"]["in_flight"] = "incomplete"
    data["snapshot"]["payload"]["complete"] = false
    data["coverage"]["in_flight"] = "incomplete"
    data["evaluations"][0]["selected"] = false
    data["candidates"] = []
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "observed state"

    # Proving sel2's in-flight set empty makes its recorded UNKNOWN
    # inconsistent.
    data = fixture("selection-record.json")
    sel2 = data["snapshot"]["payload"]["issues"].find { |i| i["issue"] == "I_kwDO_sel2" }
    sel2["in_flight"] = []
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "observed state"
  end

  def test_rejects_not_applicable_rule_with_contradictory_result
    # rules[1] is NOT_APPLICABLE + SKIP: recording PASS there is
    # contradictory evidence, so the fold yields :unknown and the READY
    # outcome can no longer stand.
    data = fixture("selection-record.json")
    assert_equal "NOT_APPLICABLE",
      data["evaluations"][0]["readiness"]["rules"][1]["applicability"]
    data["evaluations"][0]["readiness"]["rules"][1]["result"] = "PASS"
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "rule results"
  end

  def test_rejects_inconsistent_priority_evidence
    # A matched rule without a tier is contradictory (spec section 9:
    # first match assigns the tier index).
    data = fixture("selection-record.json")
    data["evaluations"][0]["priority"]["tier"] = nil
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "assigned tier"

    # An UNKNOWN predicate never matches, so a matched rule_index
    # alongside predicate_unknown is contradictory (spec section 6).
    data = fixture("selection-record.json")
    data["evaluations"][0]["priority"]["predicate_unknown"] = true
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "unknown predicate"

    # predicate_unknown with no matched rule is the legitimate default-
    # tier demotion and stays valid.
    data = fixture("selection-record.json")
    data["evaluations"][1]["priority"]["predicate_unknown"] = true
    data["digest"] = semantic_digest(data)
    assert Dan::Domain::Loader.record(data)
  end

  def test_rejects_dependency_blockers_inconsistent_with_edges
    # Give sel2 a retained edge to sel1, which is observed open — a
    # known incomplete prerequisite (spec section 8) — so sel2's fold
    # is BLOCKED and sel1 is its only blocker.
    blocker_ref = {
      "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
      "issue" => "I_kwDO_sel1"
    }
    blocked = lambda do
      data = fixture("selection-record.json")
      data["snapshot"]["payload"]["dependencies"] << {
        "source" => { "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
                      "issue" => "I_kwDO_sel2" },
        "target" => blocker_ref.dup,
        "target_ref" => nil,
        "origin" => "github_native"
      }
      data["evaluations"][1]["dependency"]["result"] = "BLOCKED"
      data
    end

    # A correctly recorded known blocker decodes.
    data = blocked.call
    data["evaluations"][1]["dependency"]["blockers"] = [blocker_ref]
    realign_payload_digest(data)
    assert Dan::Domain::Loader.record(data)

    # A missing blocker cannot stand.
    data = blocked.call
    data["evaluations"][1]["dependency"]["blockers"] = []
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "blockers do not match observed edges"

    # A duplicated blocker cannot stand.
    data = blocked.call
    data["evaluations"][1]["dependency"]["blockers"] = [blocker_ref, blocker_ref]
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "blockers do not match observed edges"

    # A fabricated blocker not among the known prerequisites cannot stand.
    data = blocked.call
    data["evaluations"][1]["dependency"]["blockers"] = [
      { "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
        "issue" => "I_kwDO_sel2" }
    ]
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "blockers do not match observed edges"
  end

  def test_duplicate_edges_dedupe_expected_blockers
    # Two identical retained edges name one prerequisite — the recorded
    # blocker set deduplicates them (spec section 8 set semantics).
    sel1 = {
      "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
      "issue" => "I_kwDO_sel1"
    }
    sel2 = {
      "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
      "issue" => "I_kwDO_sel2"
    }
    duped = lambda do
      data = fixture("selection-record.json")
      edge = {
        "source" => sel2, "target" => sel1.dup, "target_ref" => nil,
        "origin" => "github_native"
      }
      data["snapshot"]["payload"]["dependencies"].concat([edge, edge.dup])
      data["evaluations"][1]["dependency"]["result"] = "BLOCKED"
      data
    end

    # A deduplicated recorded blocker set decodes.
    data = duped.call
    data["evaluations"][1]["dependency"]["blockers"] = [sel1]
    realign_payload_digest(data)
    assert Dan::Domain::Loader.record(data)

    # Duplicating the recorded blocker to match the duplicated edge
    # cannot stand — the expected set is deduplicated.
    data = duped.call
    data["evaluations"][1]["dependency"]["blockers"] = [sel1, sel1]
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "blockers do not match observed edges"
  end

  def test_dependency_cycle_among_unresolved_members_is_blocked
    # spec section 8: a strongly connected cyclic prerequisite
    # subgraph among unresolved members is BLOCKED — members cannot
    # fold to UNKNOWN merely because no member is proven complete.
    sel1 = {
      "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
      "issue" => "I_kwDO_sel1"
    }
    sel2 = {
      "repository" => { "host" => "github.com", "repository" => "opaque-repo-id" },
      "issue" => "I_kwDO_sel2"
    }
    edge = lambda do |source, target|
      { "source" => source, "target" => target, "target_ref" => nil, "origin" => "github_native" }
    end
    cycle = lambda do
      data = fixture("selection-record.json")
      data["snapshot"]["payload"]["dependencies"].concat(
        [edge.call(sel1, sel2), edge.call(sel2, sel1)]
      )
      # sel1 can no longer be selected once its dependency is BLOCKED.
      data["evaluations"][0]["selected"] = false
      data["candidates"] = []
      data["evaluations"][0]["dependency"]["result"] = "BLOCKED"
      data["evaluations"][0]["dependency"]["blockers"] = [sel2]
      data["evaluations"][1]["dependency"]["result"] = "BLOCKED"
      data["evaluations"][1]["dependency"]["blockers"] = [sel1]
      data
    end

    # Correctly recorded cycle members decode.
    data = cycle.call
    realign_payload_digest(data)
    assert Dan::Domain::Loader.record(data)

    # A cycle member folded to UNKNOWN cannot stand.
    data = cycle.call
    data["evaluations"][0]["dependency"]["result"] = "UNKNOWN"
    data["evaluations"][0]["dependency"]["blockers"] = []
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "observed edges"

    # A complete member breaks the cycle: sel1's edge to sel2 then
    # points at a complete prerequisite and sel1 becomes selectable
    # again, while sel2 still blocks on the open sel1.
    data = cycle.call
    issue = data["snapshot"]["payload"]["issues"].find { |i| i["issue"] == "I_kwDO_sel2" }
    issue["state"] = "closed"
    issue["state_reason"] = "completed"
    data["evaluations"][0]["selected"] = true
    data["candidates"] = [sel1.merge("display_number" => 21, "tier" => 0)]
    data["evaluations"][0]["dependency"]["result"] = "RESOLVED"
    data["evaluations"][0]["dependency"]["blockers"] = []
    data["evaluations"][1]["availability"]["result"] = "BLOCKED"
    realign_payload_digest(data)
    assert Dan::Domain::Loader.record(data)
  end

  def test_rejects_candidates_out_of_tier_order
    # Rank order is tier-ascending (spec section 9): candidates naming
    # a higher-tier issue before a lower-tier one cannot stand.
    data = fixture("selection-record.json")
    first = select_issue(data, 0, 5)
    second = select_issue(data, 1, 0)
    data["candidates"] = [first.merge("tier" => 5), second.merge("tier" => 0)]
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "ascending tier order"

    # Tier-ascending candidates decode.
    data = fixture("selection-record.json")
    first = select_issue(data, 0, 0)
    second = select_issue(data, 1, 5)
    data["candidates"] = [first.merge("tier" => 0), second.merge("tier" => 5)]
    data["digest"] = semantic_digest(data)
    assert Dan::Domain::Loader.record(data)
  end

  def test_retains_external_rule_execution_metadata
    # Externally executed rules retain executable identity, argv/input
    # digests and response/observation metadata (spec section 7.1).
    data = fixture("selection-record.json")
    data["evaluations"][0]["readiness"]["rules"][0]["external"] = {
      "executable" => { "id" => "ext/section-check", "version" => 3 },
      "argv_digest" => "a" * 64,
      "input_digest" => "b" * 64,
      "response" => { "verdict" => "pass" },
      "observation" => { "exit_status" => 0 }
    }
    data["digest"] = semantic_digest(data)
    record = Dan::Domain::Loader.record(data)
    ext = record.evaluations[0].readiness.rules[0].external
    assert_equal "ext/section-check", ext.executable.id
    assert_equal 3, ext.executable.version
    assert_equal "a" * 64, ext.argv_digest
    assert_equal "b" * 64, ext.input_digest
  end

  def test_rejects_incomplete_external_execution_metadata
    data = fixture("selection-record.json")
    data["evaluations"][0]["readiness"]["rules"][0]["external"] = {
      "executable" => { "id" => "ext/x", "version" => 1 }
    }
    data["digest"] = semantic_digest(data)
    assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
  end

  def test_rejects_candidates_over_max_candidates
    data = fixture("selection-record.json")
    second_ref = select_issue(data, 1, 1)
    data["candidates"] = [data["candidates"][0], second_ref.merge("tier" => 1)]
    data["limits"]["max_candidates"] = 1
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "max_candidates"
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

  def test_rejects_selected_under_incomplete_coverage
    # spec section 6: an uncompleted required read fails the entire
    # live selection, so a record declared under incomplete observation
    # coverage cannot legitimately name a selected issue.
    incomplete = lambda do
      data = fixture("selection-record.json")
      data["coverage"]["issues"] = "incomplete"
      data["snapshot"]["payload"]["coverage"]["issues"] = "incomplete"
      data["snapshot"]["payload"]["complete"] = false
      data
    end

    # An incomplete observation still carries per-issue evidence.
    data = incomplete.call
    data["evaluations"][0]["selected"] = false
    data["candidates"] = []
    realign_payload_digest(data)
    assert Dan::Domain::Loader.record(data)

    # But it cannot name a selected issue.
    data = incomplete.call
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "incomplete observation coverage"
  end

  def test_empty_readiness_opt_in_allows_ready_with_no_applicable_rules
    # spec section 6: an issue with zero applicable mandatory rules is
    # Ready only under the policy's explicit empty-readiness opt-in;
    # the record carries that claim so the fold can be verified.
    empty = lambda do |opt_in|
      data = fixture("selection-record.json")
      readiness = data["evaluations"][1]["readiness"]
      readiness["rules"] = []
      readiness["outcome"] = "READY"
      if opt_in.nil?
        readiness.delete("empty_readiness_opt_in")
      else
        readiness["empty_readiness_opt_in"] = opt_in
      end
      data
    end

    # Under the opt-in, READY with zero applicable rules decodes and
    # round-trips.
    data = empty.call(true)
    realign_payload_digest(data)
    rec = Dan::Domain::Loader.record(data)
    assert_equal true, rec.evaluations[1].readiness.empty_readiness_opt_in
    assert Dan::Domain::Loader.record(rec.to_h)

    # Without the opt-in, READY with zero applicable rules cannot stand.
    data = empty.call(false)
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "outcome does not match recorded rule results"

    # The flag is a required wire field: a readiness object that omits
    # it is malformed, not an implicit opt-out.
    data = empty.call(nil)
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "missing required key"
  end

  def test_decode_record_deep_freezes_input_and_output
    # decode_record is public; calling it directly — not only through
    # Loader.record — must still yield a fully immutable record.
    data = fixture("selection-record.json")
    rec = Dan::Selection.decode_record(data)
    assert_predicate data, :frozen?
    assert_raises(FrozenError) { rec.policy.effective["filter"] = {} }
    assert_raises(FrozenError) do
      rec.evaluations.first.readiness.rules.first.config["section"] = "x"
    end
    assert_raises(FrozenError) { rec.evaluations.first.scope.reasons << "x" }
    assert_raises(FrozenError) { rec.operational.request_ids << "x" }
  end

  def test_rejects_observed_issue_missing_from_evaluations
    # spec sections 4/9: the record accounts for every evaluated issue
    # — an observed issue silently absent from evaluations is hidden
    # evidence, and the record must not decode.
    data = fixture("selection-record.json")
    data["evaluations"].delete_if { |e| e["issue"]["issue"] == "I_kwDO_sel2" }
    data["digest"] = semantic_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "observed issue missing from evaluations"
  end

  def test_rejects_contradictory_complete_flag_in_payload
    # A payload claiming complete: false while every coverage aspect is
    # complete is contradictory input — rejected at snapshot load, so a
    # record can never ground a selection on it.
    data = fixture("selection-record.json")
    data["snapshot"]["payload"]["complete"] = false
    realign_payload_digest(data)
    error = assert_raises(Dan::Schema::Error) { Dan::Domain::Loader.record(data) }
    assert_includes error.message, "complete"
  end

  # Digest over the semantic document the same way Record#semantic_h
  # shapes it, so a mutated wire document carries a valid digest.
  def semantic_digest(data)
    doc = data.reject { |key, _| key == "digest" || key == "operational" }
    doc["snapshot"] = doc["snapshot"].reject { |key, _| key == "payload" }
    Dan::Schema::CanonicalJson.digest(Dan::Selection::Record.digest_prefix, doc)
  end

  # Marks an evaluation selected with the stage outcomes a selectable
  # issue requires, returning its issue ref for building candidates.
  def select_issue(data, index, tier)
    entry = data["evaluations"][index]
    entry["selected"] = true
    entry["scope"]["result"] = "ELIGIBLE"
    entry["readiness"]["outcome"] = "READY"
    entry["readiness"]["rules"] = [
      {
        "rule_id" => "builtin/required_section", "rule_version" => 1,
        "applicability" => "APPLICABLE", "result" => "PASS",
        "reason_code" => "section_present", "evidence" => nil,
        "config" => { "section" => "Acceptance Criteria" }
      }
    ]
    entry["dependency"]["result"] = "RESOLVED"
    entry["availability"]["result"] = "AVAILABLE"
    entry["priority"]["tier"] = tier
    issue = entry["issue"]
    payload = data["snapshot"]["payload"]
    if payload
      payload_issue = payload["issues"]&.find do |i|
        i["issue"] == issue["issue"]
      end
      if payload_issue
        payload_issue["revision"] ||= "rev-selected"
        payload_issue["content_digest"] ||= "c" * 64
        payload_issue["in_flight"] ||= []
      end
      payload["dependencies"].delete_if { |e| e["source"]["issue"] == issue["issue"] }
      realign_payload_digest(data)
    end
    issue
  end

  # Realigns the declared snapshot digest and the record digest after a
  # payload mutation so only the check under test can reject.
  def realign_payload_digest(data)
    payload = data["snapshot"]["payload"]
    data["snapshot"]["digest"] = Dan::Schema::CanonicalJson.digest(
      Dan::Domain::Snapshot.digest_prefix,
      payload.reject { |key, _| key == "observed_at" }
    )
    data["digest"] = semantic_digest(data)
  end

  # FIND-004 closure: dependency blocker validation sorts and compares whole
  # IssueIdentity objects; IssueIdentity equality is exactly the scoped
  # (host, repository, issue) triple, so no unvalidated extra field exists.
  def test_issue_identity_equality_is_exactly_scoped_triple
    repo = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "R_x")
    a = Dan::Domain::IssueIdentity.new(repository: repo, issue: "I_1")
    b = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(host: "github.com", repository: "R_x"), issue: "I_1"
    )
    c = Dan::Domain::IssueIdentity.new(repository: repo, issue: "I_2")
    d = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(host: "github.com", repository: "R_y"), issue: "I_1"
    )
    assert_equal a, b
    assert_equal a.hash, b.hash
    refute_equal a, c
    refute_equal a, d
    assert_equal a.to_h.keys.sort, %i[issue repository]
  end

end
