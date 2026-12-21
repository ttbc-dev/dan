# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "digest"

class TestTaisanWire < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  FIXTURES = File.expand_path("fixtures/taisan", __dir__)
  SCHEMA_PATH = File.join(ROOT, "schemas", "taisan.selector-protocol.v1.schema.json")
  PIN_PATH = File.join(ROOT, "docs", "pins", "taisan-selector-protocol.json")

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, name)))
  end

  def taisan_schema
    JSON.parse(File.read(SCHEMA_PATH))
  end

  def taisan_validator
    Dan::Schema::Validator.new(taisan_schema)
  end

  def snapshot
    Dan::Domain::Loader.snapshot(fixture("snapshot.json"))
  end

  def registry
    fixture("policy-revision.json")
  end

  def request
    fixture("request.json")
  end

  def wire
    Dan::Taisan::Wire
  end

  def wire_issue(ident: "I_kwDO_issue1", number: 11, title: "Add rate limiting",
                 body: "b", revision: "rev-1", content_digest: nil)
    digest = content_digest || (title.nil? ? "d" * 64 : wire.issue_content_digest(title, body))
    Dan::Domain::Issue.new(
      ref: Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(
          repository: Dan::Domain::RepositoryRef.new(host: "github.com", repository: "opaque-repo-a"),
          issue: ident
        ),
        display_number: number
      ),
      revision: revision, content_digest: digest, title: title, body: body,
      labels: [], milestone: nil, state: :open, state_reason: nil,
      created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z",
      in_flight: []
    )
  end

  # INV-007: the vendored schema is the pinned Taisan file and is
  # registered in Dan's schema registry.
  def test_pin_and_vendored_schema_match
    pin = JSON.parse(File.read(PIN_PATH))
    pinned = pin["source"]["files"]["docs/selector-protocol.schema.json"]
    actual = Digest::SHA256.file(SCHEMA_PATH).hexdigest

    assert_equal pinned["sha256"], actual
    assert_equal "schemas/taisan.selector-protocol.v1.schema.json", pinned["vendored_as"]
    assert_equal "f09179d12465934d607729697f9f887f993aa52b", pin["source"]["commit"]
    refute_nil Dan::Schema.document("taisan.selector-protocol/v1")
  end

  # INV-007, INV-009: every wire fixture validates against the pinned
  # Taisan schema; no field outside the pinned schema is emitted.
  def test_fixtures_validate_against_pinned_taisan_schema
    validator = taisan_validator
    %w[request.json success-response.json empty-response.json failure-response.json].each do |name|
      errors = validator.errors_for(fixture(name))
      assert_empty errors.map(&:code), "fixture #{name} failed Taisan schema: #{errors.map(&:message).join('; ')}"
    end

    assert_equal "ok", fixture("success-response.json")["status"]
    assert_equal "error", fixture("failure-response.json")["status"]
    assert_nil fixture("request.json")["status"]

    candidate = fixture("success-response.json")["candidates"].first
    assert_equal 1, candidate["sources"].length
    refute candidate["task"].key?("verification_writable_paths")
    refute_includes File.read(SCHEMA_PATH), "verification_writable_paths"
    pin = JSON.parse(File.read(PIN_PATH))
    assert_equal "task.verification_writable_paths", pin["mismatch_blockers"].first["field"]
  end

  # INV-002: s1-issue-v1 digest vectors, including Taisan's own vector
  # and the snapshot fixture's retained content digests.
  def test_s1_issue_v1_digest_vectors
    assert_equal "a3822a0c4ff071ac92ea31e44a9fd1715fba33e650e7c4aa6f633e546dc3655e",
                 wire.issue_content_digest("a title", "a body")

    snap = snapshot
    snap.issues.each do |issue|
      assert_equal issue.content_digest,
                   wire.issue_content_digest(issue.title, issue.body),
                   "snapshot fixture digest mismatch for #{issue.identity.issue}"
    end
  end

  # INV-003: proposal-v1 key vectors — Taisan's documented grouped
  # example key and the Dan singleton fixture key.
  def test_proposal_key_vectors
    grouped_sources = [
      {
        "issue" => {
          "repository" => { "host" => "public-host", "repository" => "repo-17" },
          "issue" => "issue-21", "display_number" => 21
        },
        "revision" => "revision-3", "content_digest" => "content-21"
      },
      {
        "issue" => {
          "repository" => { "host" => "public-host", "repository" => "repo-17" },
          "issue" => "issue-22", "display_number" => 22
        },
        "revision" => "revision-3", "content_digest" => "content-22"
      }
    ]
    grouped_task = {
      "intent" => "Document the parser and its error cases together.",
      "constraints" => ["Keep the public API unchanged."],
      "verification_argv" => ["cargo", "test", "-p", "example-library"]
    }
    grouped_key = wire.proposal_key(
      selector: "public-issue-selector", selector_version: 1, policy_revision: 7,
      sources: grouped_sources, task: grouped_task, required_permissions: ["workspace_write"]
    )
    assert_equal "b636ae575bbef3269289f01a74a10fe1b10502572e1fe40bf6426c2798f57447", grouped_key

    dan_candidate = fixture("success-response.json")["candidates"].first
    dan_key = wire.proposal_key(
      selector: dan_candidate["selector"],
      selector_version: dan_candidate["selector_version"],
      policy_revision: dan_candidate["policy_revision"],
      sources: dan_candidate["sources"],
      task: dan_candidate["task"],
      required_permissions: dan_candidate["required_permissions"]
    )
    assert_equal "d1db8aede4091765dee1d4126fa3de8371cdb6291b08c8ad6b72bf8ea3caa145", dan_key
    assert_equal dan_candidate["key"], dan_key
  end

  # INV-003: identity excludes display_number, request_id, rank and
  # provenance: changing display metadata never changes the key.
  def test_proposal_key_excludes_display_metadata
    candidate = fixture("success-response.json")["candidates"].first
    changed_sources = JSON.parse(JSON.generate(candidate["sources"]))
    changed_sources[0]["issue"]["display_number"] = nil

    key = wire.proposal_key(
      selector: candidate["selector"], selector_version: candidate["selector_version"],
      policy_revision: candidate["policy_revision"], sources: changed_sources,
      task: candidate["task"], required_permissions: candidate["required_permissions"]
    )
    assert_equal candidate["key"], key
  end

  # INV-004: policy_revision resolution is fail-closed.
  def test_policy_revision_resolution_is_fail_closed
    ok = wire.resolve_policy(request: request, registry: registry)
    assert_nil ok.failure_code
    assert_instance_of Dan::Policy::Config, ok.policy["config"]
    assert_nil ok.policy["profile"]
    assert_equal ["Do not change public interfaces."], ok.policy["task_defaults"]["constraints"]

    version = request.merge("protocol_version" => "2")
    assert_equal "unsupported_version",
                 wire.resolve_policy(request: version, registry: registry).failure_code

    capability = request.merge("capabilities" => ["grouped_sources_v1", "extra"])
    assert_equal "unsupported_capability",
                 wire.resolve_policy(request: capability, registry: registry).failure_code

    bad_request = request.merge("unknown_field" => true)
    assert_equal "invalid_request",
                 wire.resolve_policy(request: bad_request, registry: registry).failure_code

    bad_registry = JSON.parse(JSON.generate(registry))
    bad_registry["policy_revision"] = 8
    assert_equal "invalid_request",
                 wire.resolve_policy(request: request, registry: bad_registry).failure_code

    wrong_selector = JSON.parse(JSON.generate(registry))
    wrong_selector["selector"] = "other"
    assert_equal "invalid_request",
                 wire.resolve_policy(request: request, registry: wrong_selector).failure_code

    wrong_version = JSON.parse(JSON.generate(registry))
    wrong_version["selector_version"] = 2
    assert_equal "invalid_request",
                 wire.resolve_policy(request: request, registry: wrong_version).failure_code

    unknown_profile = JSON.parse(JSON.generate(registry))
    unknown_profile["profile"] = "missing"
    assert_equal "invalid_request",
                 wire.resolve_policy(request: request, registry: unknown_profile).failure_code

    invalid_config = JSON.parse(JSON.generate(registry))
    invalid_config["config"] = { "schema" => "dan.config/v1" }
    assert_equal "invalid_request",
                 wire.resolve_policy(request: request, registry: invalid_config).failure_code

    schema_invalid_registry = JSON.parse(JSON.generate(registry))
    schema_invalid_registry.delete("task_defaults")
    assert_equal "invalid_request",
                 wire.resolve_policy(request: request, registry: schema_invalid_registry).failure_code
  end

  # INV-005, INV-003: proposing the fixture issue reproduces the success
  # fixture candidate and response exactly.
  def test_propose_builds_fixture_candidate
    snap = snapshot
    result = wire.propose(
      issue: snap.issues.first, request: request, registry: registry, snapshot: snap
    )

    assert_nil result.failure_code
    expected = fixture("success-response.json")["candidates"].first
    assert_equal expected, JSON.parse(JSON.generate(result.candidate))

    response = wire.success_response(request: request, candidates: [result.candidate])
    assert_equal fixture("success-response.json"), JSON.parse(JSON.generate(response))
  end

  # INV-004, INV-005: fail-closed candidate mapping for unbound sources,
  # digest contradictions and constraint overflow.
  def test_propose_fails_closed
    snap = snapshot
    unbound = wire_issue(revision: nil)
    result = wire.propose(issue: unbound, request: request, registry: registry, snapshot: snap)
    assert_equal "internal_error", result.failure_code
    assert_equal "unbound_source", result.detail

    mismatched = wire_issue(content_digest: "c" * 64)
    result = wire.propose(issue: mismatched, request: request, registry: registry, snapshot: snap)
    assert_equal "internal_error", result.failure_code
    assert_equal "content_digest_mismatch", result.detail

    overflow_registry = JSON.parse(JSON.generate(registry))
    overflow_registry["task_defaults"]["constraints"] = (1..64).map { |i| "default constraint " + i.to_s }
    overflow_request = request.merge("task_constraints" => ["Run the full test suite."])
    result = wire.propose(
      issue: wire_issue, request: overflow_request, registry: overflow_registry, snapshot: snap
    )
    assert_equal "member_limit", result.failure_code
    assert_equal "task_bounds", result.detail
  end

  # INV-005: request-bound field provenance.
  def test_request_bound_field_provenance
    snap = snapshot
    issue = snap.issues.first
    result = wire.propose(issue: issue, request: request, registry: registry, snapshot: snap)
    candidate = result.candidate

    assert_equal "dan", candidate["selector"]
    assert_equal 1, candidate["selector_version"]
    assert_equal 7, candidate["policy_revision"]
    assert_equal ["bundle", "exec", "rake"], candidate["task"]["verification_argv"]
    assert_equal ["read_repository", "workspace_write"], candidate["required_permissions"]
    assert_equal ["Do not change public interfaces.", "Run the full test suite."],
                 candidate["task"]["constraints"]
    assert_equal "Add rate limiting", candidate["task"]["intent"]
    assert_equal 11, candidate["sources"].first["issue"]["display_number"]
    assert_equal({ "snapshot_cursor" => nil, "fetched_unix_seconds" => 1_797_638_400 },
                 candidate["provenance"])

    # A null display_number is retained explicitly on the wire.
    no_number = wire_issue(number: nil)
    null_number_candidate = wire.propose(
      issue: no_number, request: request, registry: registry, snapshot: snap
    ).candidate
    assert_nil null_number_candidate["sources"].first["issue"]["display_number"]

    response = wire.success_response(request: request, candidates: [candidate])
    assert_equal "req-001", response["request_id"]
    assert_equal "1", response["protocol_version"]
    assert_equal ["grouped_sources_v1"], response["capabilities"]
    assert_equal "ok", response["status"]
  end

  # INV-006: deterministic intent derivation.
  def test_deterministic_intent_derivation
    folded = wire_issue(title: "Add\t\nrate  limiting\x7f!")
    assert_equal "Add rate  limiting !", wire.intent_for(folded)

    whitespace_only = wire_issue(title: " \t\n ", number: 11)
    assert_equal "Address issue #11", wire.intent_for(whitespace_only)

    missing_title_with_number = wire_issue(title: nil, number: 12)
    assert_equal "Address issue #12", wire.intent_for(missing_title_with_number)

    missing_title_no_number = wire_issue(title: nil, number: nil, ident: "I_opaque")
    assert_equal "Address issue github.com/opaque-repo-a/I_opaque",
                 wire.intent_for(missing_title_no_number)

    intent = wire.intent_for(folded)
    refute_match(/[\u0000-\u001f\u007f-\u009f]/, intent)
    assert_operator intent.bytesize, :>=, 1
    assert_operator intent.bytesize, :<=, 16_384
    assert_equal intent, wire.intent_for(folded)
  end

  # INV-001, INV-005: provenance epoch derivation without a clock.
  def test_provenance_epoch_derivation
    snap = snapshot
    assert_equal({ "snapshot_cursor" => nil, "fetched_unix_seconds" => 1_797_638_400 },
                 wire.provenance_for(snap))

    assert_equal 0, wire.epoch_seconds("1970-01-01T00:00:00Z")
    assert_equal 1_709_164_800, wire.epoch_seconds("2024-02-29T00:00:00Z")
    assert_equal 1_797_638_400, wire.epoch_seconds("2026-12-19T00:00:00.999Z")
    assert_nil wire.epoch_seconds(nil)
    assert_nil wire.epoch_seconds("2026-12-19T00:00:00+09:00")
    assert_nil wire.epoch_seconds("2026-13-19T00:00:00Z")
    assert_nil wire.epoch_seconds("2026-12-19T25:00:00Z")

    # FIND-001: impossible calendar dates and pre-1970 instants are
    # unparseable (nil), never a fabricated or schema-invalid epoch.
    assert_nil wire.epoch_seconds("2026-02-30T00:00:00Z")
    assert_nil wire.epoch_seconds("2025-02-29T00:00:00Z")
    assert_nil wire.epoch_seconds("2026-04-31T00:00:00Z")
    assert_nil wire.epoch_seconds("1969-12-31T23:59:59Z")
    assert_nil wire.epoch_seconds("0001-01-01T00:00:00Z")
  end

  # INV-008: failure response discipline.
  def test_failure_response_discipline
    wire::FAILURE_CODES.each do |code|
      response = wire.failure_response(request_id: "req-001", code: code)
      assert_equal "1", response["protocol_version"]
      assert_equal "req-001", response["request_id"]
      assert_equal "error", response["status"]
      assert_equal code, response["error"]["code"]
      message = response["error"]["message"]
      assert_operator message.bytesize, :>=, 1
      assert_operator message.bytesize, :<=, 256
      refute_match(/[\u0000-\u001f\u007f-\u009f]/, message)
      assert_empty taisan_validator.errors_for(JSON.parse(JSON.generate(response)))
    end

    assert_nil wire.failure_response(request_id: nil, code: "invalid_request")["request_id"]
    assert_nil wire.failure_response(request_id: "bad\nid", code: "invalid_request")["request_id"]
    assert_nil wire.failure_response(request_id: "x" * 600, code: "invalid_request")["request_id"]

    overlong = wire.failure_response(
      request_id: "req-001", code: "invalid_request", message: "x" * 300
    )
    assert_equal wire::FAILURE_MESSAGES["invalid_request"], overlong["error"]["message"]

    custom = wire.failure_response(
      request_id: "req-001", code: "source_unavailable", message: "GitHub read timed out."
    )
    assert_equal "GitHub read timed out.", custom["error"]["message"]

    assert_raises(ArgumentError) do
      wire.failure_response(request_id: "req-001", code: "not_a_code")
    end

    assert_equal fixture("failure-response.json"),
                 JSON.parse(JSON.generate(wire.failure_response(request_id: "req-001", code: "invalid_request")))
  end

  # INV-005, INV-007: success responses never exceed max_candidates.
  def test_success_response_bounds
    candidate = fixture("success-response.json")["candidates"].first
    request_one = request.merge("max_candidates" => 1)

    assert_raises(ArgumentError) do
      wire.success_response(request: request_one, candidates: [candidate, candidate])
    end

    empty = wire.success_response(request: request_one, candidates: [])
    assert_equal fixture("empty-response.json"), JSON.parse(JSON.generate(empty))
  end

  # INV-007: propose does not mutate or freeze caller inputs.
  def test_input_immutability
    snap = snapshot
    req = request
    reg = registry
    original = JSON.generate([req, reg])
    result = wire.propose(issue: snap.issues.first, request: req, registry: reg, snapshot: snap)

    assert_nil result.failure_code
    assert_equal original, JSON.generate([req, reg])
    refute req.frozen?
    refute reg.frozen?
  end
end
