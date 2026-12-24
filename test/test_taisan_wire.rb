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
      details = errors.map { |v| "#{v.path.join('/')}: #{v.code}" }.join("; ")
      assert_empty errors.map(&:code), "fixture #{name} failed Taisan schema: #{details}"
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
    assert_equal "a49da6a1b3afb4329ffc90ba2e6a92eb3b8aa247dda2d99e3125368e2d04bd5d", dan_key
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

    # FIND-001: a config carrying non-JSON-shaped values fails closed —
    # invalid_request, never an escaping exception from the copy path.
    odd_config = JSON.parse(JSON.generate(registry))
    odd_config["config"]["repository_policy"]["readiness"]["rules"] = [
      { "type" => :not_a_string, "version" => 1 }
    ]
    assert_equal "invalid_request",
                 wire.resolve_policy(request: request, registry: odd_config).failure_code
  end

  # INV-004: request validation runs against the request member of the
  # pinned schema — a structurally valid success or failure message is
  # not a request and fails invalid_request instead of crashing on the
  # missing request fields.
  def test_protocol_messages_of_other_kinds_are_not_requests
    assert wire.request_valid?(request)

    success_doc = fixture("success-response.json")
    refute wire.request_valid?(success_doc)
    assert_equal "invalid_request",
                 wire.resolve_policy(request: success_doc, registry: registry).failure_code

    failure_doc = fixture("failure-response.json")
    refute wire.request_valid?(failure_doc)
    result = wire.resolve_policy(request: failure_doc, registry: registry)
    refute_nil result.failure_code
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

    # INV-005: a registry default constraint that fits the schema's
    # character bound (maxLength 4096) but exceeds the normative
    # 4,096-byte wire bound fails member_limit, never truncates.
    over_bytes = JSON.parse(JSON.generate(registry))
    over_bytes["task_defaults"]["constraints"] = ["あ" * 1_500]
    result = wire.propose(issue: wire_issue, request: request, registry: over_bytes, snapshot: snap)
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

    response = wire.success_response(request: request, candidates: [candidate])
    assert_equal "req-001", response["request_id"]
    assert_equal "1", response["protocol_version"]
    assert_equal ["grouped_sources_v1"], response["capabilities"]
    assert_equal "ok", response["status"]
  end

  # #51 / INV-001: a live-shaped GitHub snapshot keeps the node_id as its
  # internal identity but emits the decimal display_number as the
  # Taisan source-binding issue identity (Taisan read_issue parses a
  # positive u64).
  def test_issue_51_taisan_source_identity_is_decimal_display_number
    snap = snapshot
    issue = snap.issues.first
    assert_equal "I_kwDO_issue1", issue.identity.issue
    assert_equal 11, issue.display_number

    result = wire.propose(issue: issue, request: request, registry: registry, snapshot: snap)
    assert_nil result.failure_code
    emitted = result.candidate["sources"].first["issue"]["issue"]
    assert_equal "11", emitted
    assert_match(/\A[1-9][0-9]*\z/, emitted)
    assert_operator emitted.to_i, :>=, 1
    assert_operator emitted.to_i, :<=, 2**64 - 1
    refute_equal issue.identity.issue, emitted
    assert_equal 11, result.candidate["sources"].first["issue"]["display_number"]

    live_shape = wire_issue(ident: "I_kwDOWRKngM8AAAABpqQH2w", number: 488)
    live_result = wire.propose(
      issue: live_shape, request: request, registry: registry, snapshot: snap
    )
    assert_nil live_result.failure_code
    assert_equal "488", live_result.candidate["sources"].first["issue"]["issue"]
  end

  # #51 / INV-002: an issue without a usable display_number fails closed
  # with a bounded internal_error and no guessed identity.
  def test_issue_51_unusable_display_number_fails_closed
    snap = snapshot
    [nil, 0, -1, "11", 2**64, 2**64 - 1 + 1].each do |bad_number|
      issue = wire_issue(number: bad_number)
      result = wire.propose(issue: issue, request: request, registry: registry, snapshot: snap)
      assert_equal "internal_error", result.failure_code, "display_number=#{bad_number.inspect}"
      assert_equal "unusable_issue_identity", result.detail, "display_number=#{bad_number.inspect}"
      assert_nil result.candidate
      refute_includes result.inspect, issue.identity.issue
    end

    # The upper bound is usable (u64 max is a positive decimal u64).
    max_issue = wire_issue(number: 18_446_744_073_709_551_615)
    max_result = wire.propose(
      issue: max_issue, request: request, registry: registry, snapshot: snap
    )
    assert_nil max_result.failure_code
    assert_equal "18446744073709551615",
                 max_result.candidate["sources"].first["issue"]["issue"]

    assert_raises(ArgumentError) { wire.sources_for(wire_issue(number: nil)) }
  end

  # #51 / INV-003: proposal_key is computed over the emitted decimal
  # source identity and matches Taisan's semantic_payload derivation.
  def test_issue_51_proposal_key_matches_taisan_semantic_payload_for_emitted_identity
    snap = snapshot
    issue = snap.issues.first
    result = wire.propose(issue: issue, request: request, registry: registry, snapshot: snap)
    candidate = result.candidate
    source = candidate["sources"].first
    assert_equal "11", source["issue"]["issue"]

    payload = {
      "schema" => "proposal-v1",
      "selector" => candidate["selector"],
      "selector_version" => candidate["selector_version"],
      "policy_revision" => candidate["policy_revision"],
      "sources" => [
        {
          "host" => source["issue"]["repository"]["host"],
          "repository" => source["issue"]["repository"]["repository"],
          "issue" => source["issue"]["issue"],
          "revision" => source["revision"],
          "content_digest" => source["content_digest"]
        }
      ],
      "task" => {
        "intent" => candidate["task"]["intent"],
        "constraints" => candidate["task"]["constraints"],
        "verification_argv" => candidate["task"]["verification_argv"]
      },
      "required_permissions" => candidate["required_permissions"]
    }
    expected_key = Digest::SHA256.hexdigest(
      "proposal-v1:" + Dan::Schema::CanonicalJson.emit(payload)
    )
    assert_equal expected_key, candidate["key"]
    assert_equal candidate["key"],
                 wire.proposal_key(
                   selector: candidate["selector"],
                   selector_version: candidate["selector_version"],
                   policy_revision: candidate["policy_revision"],
                   sources: candidate["sources"],
                   task: candidate["task"],
                   required_permissions: candidate["required_permissions"]
                 )

    # A key computed from the internal node_id identity is not the emitted key.
    old_sources = JSON.parse(JSON.generate(candidate["sources"]))
    old_sources[0]["issue"]["issue"] = issue.identity.issue
    refute_equal candidate["key"],
                 wire.proposal_key(
                   selector: candidate["selector"],
                   selector_version: candidate["selector_version"],
                   policy_revision: candidate["policy_revision"],
                   sources: old_sources,
                   task: candidate["task"],
                   required_permissions: candidate["required_permissions"]
                 )
  end

  # INV-006: deterministic intent derivation.
  def test_deterministic_intent_derivation
    folded = wire_issue(title: "Add\t\nrate  limiting\x7f!")
    assert_equal "Add rate  limiting !", wire.intent_for(folded)

    whitespace_only = wire_issue(title: " \t\n ", number: 11)
    assert_equal "Address issue #11", wire.intent_for(whitespace_only)

    # INV-001: Unicode White_Space is not ASCII whitespace — String#strip
    # keeps U+00A0/U+3000, so a title made solely of them must still fall
    # back instead of emitting a whitespace-only intent.
    unicode_whitespace_only = wire_issue(title: "\u{00A0}\u{1680}\u{2000}\u{3000}", number: 13)
    assert_equal "Address issue #13", wire.intent_for(unicode_whitespace_only)

    unicode_padded = wire_issue(title: "\u{3000}Add rate limiting\u{00A0}")
    assert_equal "Add rate limiting", wire.intent_for(unicode_padded)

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

    # INV-004: an unsafe request_id cannot be echoed exactly, so no valid
    # success response exists — fail closed instead of emitting one.
    assert_raises(ArgumentError) do
      wire.success_response(request: request.merge("request_id" => "あ" * 200), candidates: [])
    end
    assert_raises(ArgumentError) do
      wire.success_response(request: request.merge("request_id" => "bad\nid"), candidates: [])
    end
    assert_raises(ArgumentError) do
      wire.success_response(request: request.merge("request_id" => nil), candidates: [])
    end

    # INV-001: a missing, non-integer or out-of-range max_candidates is not
    # a protocol bound, so no bounded success response exists — fail
    # closed rather than emit an unbounded candidate list.
    assert_raises(ArgumentError) do
      wire.success_response(request: request.merge("max_candidates" => nil), candidates: [])
    end
    assert_raises(ArgumentError) do
      no_limit = request.dup
      no_limit.delete("max_candidates")
      wire.success_response(request: no_limit, candidates: [])
    end
    assert_raises(ArgumentError) do
      wire.success_response(request: request.merge("max_candidates" => "2"), candidates: [])
    end
    assert_raises(ArgumentError) do
      wire.success_response(request: request.merge("max_candidates" => 2.0), candidates: [])
    end
    assert_raises(ArgumentError) do
      wire.success_response(request: request.merge("max_candidates" => 0), candidates: [])
    end
    assert_raises(ArgumentError) do
      wire.success_response(request: request.merge("max_candidates" => 33), candidates: [])
    end
  end

  # INV-003: the normative byte bounds are receiver-enforced on top of
  # the schema's character maxLength — schema-valid requests whose wire
  # strings exceed them resolve to input_limit, never invalid_request.
  def test_request_byte_bounds_fail_input_limit
    snap = snapshot

    # 200 chars x 3 bytes = 600 bytes > 512, still under maxLength 512.
    multibyte_id = "あ" * 200
    over_id = request.merge("request_id" => multibyte_id)
    assert_equal "input_limit", wire.resolve_policy(request: over_id, registry: registry).failure_code

    over_repo = request.merge(
      "repositories" => [{ "host" => "github.com", "repository" => multibyte_id }]
    )
    assert_equal "input_limit",
                 wire.resolve_policy(request: over_repo, registry: registry).failure_code

    over_excluded = request.merge(
      "excluded_sources" => [request["excluded_sources"].first.merge("issue" => multibyte_id)]
    )
    assert_equal "input_limit",
                 wire.resolve_policy(request: over_excluded, registry: registry).failure_code

    over_constraint = request.merge("task_constraints" => ["あ" * 1_500])
    assert_equal "input_limit",
                 wire.resolve_policy(request: over_constraint, registry: registry).failure_code

    over_argv_member = request.merge("verification_argv" => ["あ" * 1_500])
    assert_equal "input_limit",
                 wire.resolve_policy(request: over_argv_member, registry: registry).failure_code

    # Each member is within 4,096 bytes but the 32-member total exceeds
    # the normative 16,384-byte verification_argv bound.
    argv_total = request.merge("verification_argv" => Array.new(32) { "x" * 1_024 })
    assert_equal "input_limit",
                 wire.resolve_policy(request: argv_total, registry: registry).failure_code

    over_permission = request.merge("required_permissions" => ["あ" * 50])
    assert_equal "input_limit",
                 wire.resolve_policy(request: over_permission, registry: registry).failure_code

    # FIND-004: the byte-bound gate fails fast on a non-Hash argument.
    assert_raises(ArgumentError) { wire.request_within_byte_bounds?(nil) }

    # propose propagates the same failure code and emits no candidate.
    result = wire.propose(
      issue: snap.issues.first, request: over_constraint, registry: registry, snapshot: snap
    )
    assert_equal "input_limit", result.failure_code
    assert_nil result.candidate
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

    # INV-002: the embedded config is decoded on a private copy — no
    # object reachable from the caller's registry may be frozen.
    refute reg["config"].frozen?
    refute reg["config"]["repository_policy"].frozen?
    refute reg["config"]["selection_profiles"].frozen?
    refute reg["task_defaults"].frozen?
    refute reg["task_defaults"]["constraints"].frozen?

    # FIND-002: the returned Resolution shares no caller objects — a
    # post-resolution mutation cannot leak into the resolved policy.
    resolved = wire.resolve_policy(request: req, registry: reg)
    reg["task_defaults"]["constraints"] << "mutated after resolution"
    refute_includes resolved.policy["task_defaults"]["constraints"], "mutated after resolution"

    # FIND-005: the resolved profile is a private copy too — mutating
    # the registry's profile string cannot leak into the Resolution.
    profiled = JSON.parse(JSON.generate(reg))
    profiled["config"]["selection_profiles"] = {
      "default" => { "filter" => nil, "priority" => nil }
    }
    profiled["profile"] = +"default"
    with_profile = wire.resolve_policy(request: req, registry: profiled)
    assert_nil with_profile.failure_code
    assert_equal "default", with_profile.policy["profile"]
    profiled["profile"].replace("other")
    assert_equal "default", with_profile.policy["profile"]

    # FIND-006: the copy fails closed on non-JSON-shaped data — a
    # non-string key or a non-scalar object raises Schema::Error instead
    # of passing the caller's object through by identity.
    assert_raises(Dan::Schema::Error) { wire.private_copy("k" => Object.new) }
    assert_raises(Dan::Schema::Error) { wire.private_copy({ :k => 1 }) }
  end

  # INV-006: the emitted candidate and response share no mutable objects
  # with caller inputs — mutating request strings, domain strings or the
  # candidates array after the fact cannot change an emitted field or
  # leave the proposal-v1 key stale.
  def test_emitted_wire_values_are_private_copies
    snap = snapshot
    req = request
    issue = wire_issue(revision: +"rev-mutable")
    result = wire.propose(issue: issue, request: req, registry: registry, snapshot: snap)
    assert_nil result.failure_code
    candidate = result.candidate
    emitted = JSON.parse(JSON.generate(candidate))

    req["task_constraints"][0].replace("MUTATED CONSTRAINT")
    req["required_permissions"][0].replace("mutated_permission")
    req["verification_argv"][0].replace("mutated")
    req["selector"].replace("other-selector")
    issue.revision.replace("hacked-revision")
    issue.content_digest.replace("e" * 64)

    assert_equal emitted, JSON.parse(JSON.generate(candidate))
    assert_equal emitted["key"],
                 wire.proposal_key(
                   selector: candidate["selector"],
                   selector_version: candidate["selector_version"],
                   policy_revision: candidate["policy_revision"],
                   sources: candidate["sources"],
                   task: candidate["task"],
                   required_permissions: candidate["required_permissions"]
                 )

    # Responses emit private copies of the echoed id and the candidate
    # list too — post-emission mutation of the inputs cannot leak in.
    candidates = [candidate]
    response = wire.success_response(request: req, candidates: candidates)
    req["request_id"].replace("mutated-id")
    candidates << candidate
    assert_equal "req-001", response["request_id"]
    assert_equal 1, response["candidates"].length
  end

  # INV-007: wire-string safety helpers fail closed on invalid UTF-8 —
  # nil request_id / fixed message instead of an escaping exception.
  def test_wire_safety_helpers_reject_invalid_utf8
    bad = "\xff\xfe".dup.force_encoding(Encoding::UTF_8)

    response = wire.failure_response(request_id: bad, code: "invalid_request")
    assert_nil response["request_id"]

    fallback = wire.failure_response(
      request_id: "req-001", code: "invalid_request", message: bad
    )
    assert_equal wire::FAILURE_MESSAGES["invalid_request"], fallback["error"]["message"]

    ok = +"req-ok"
    echoed = wire.failure_response(request_id: ok, code: "invalid_request")
    ok.replace("mutated")
    assert_equal "req-ok", echoed["request_id"]

    # FIND-002: the emitted code is a private copy too — mutating the
    # caller's code string after the call cannot corrupt the response.
    mutable_code = +"invalid_request"
    coded = wire.failure_response(request_id: "req-001", code: mutable_code)
    mutable_code.replace("hacked")
    assert_equal "invalid_request", coded["error"]["code"]
  end

  # INV-007: emitted wire strings carry the UTF-8 encoding tag — a
  # caller-supplied string whose bytes are valid UTF-8 but whose tag is
  # not (e.g. ASCII-8BIT) must not reach the wire tagged, or JSON
  # serialization would raise at emit time.
  def test_emitted_wire_strings_carry_utf8_encoding
    binary_id = "あ".dup.force_encoding(Encoding::ASCII_8BIT)
    assert_equal Encoding::ASCII_8BIT, binary_id.encoding

    response = wire.failure_response(request_id: binary_id, code: "invalid_request")
    assert_equal "あ", response["request_id"]
    assert_equal Encoding::UTF_8, response["request_id"].encoding
    JSON.generate(response)

    binary_message = "source down".dup.force_encoding(Encoding::ASCII_8BIT)
    custom = wire.failure_response(
      request_id: "req-001", code: "source_unavailable", message: binary_message
    )
    assert_equal Encoding::UTF_8, custom["error"]["message"].encoding
    JSON.generate(custom)

    # The same tag normalization applies to request-derived fields in a
    # proposed candidate (selector passes the schema pattern on bytes).
    snap = snapshot
    binary_selector = request.merge("selector" => "dan".dup.force_encoding(Encoding::ASCII_8BIT))
    result = wire.propose(
      issue: snap.issues.first, request: binary_selector, registry: registry, snapshot: snap
    )
    assert_nil result.failure_code
    assert_equal Encoding::UTF_8, result.candidate["selector"].encoding
    JSON.generate(JSON.parse(JSON.generate(result.candidate)))
  end

  # INV-007: caller strings are retagged UTF-8 before dedupe — a
  # non-UTF-8 tag on identical bytes must not let a duplicate survive
  # uniq and reach the wire as a repeated element. ("é" as UTF-8 and as
  # ASCII-8BIT are neither == nor eql?, so the request schema's
  # uniqueItems check and a raw Array#uniq both keep them.)
  def test_mixed_tag_strings_dedupe_on_utf8_bytes
    binary = "é".dup.force_encoding(Encoding::ASCII_8BIT)

    constraints = Dan::Taisan::Wire.constraints_for(["é", binary])
    assert_equal ["é"], constraints
    assert constraints.all? { |c| c.encoding == Encoding::UTF_8 }

    permissions =
      Dan::Taisan::Wire.permissions_for(["é", "é".dup.force_encoding(Encoding::ASCII_8BIT)])
    assert_equal ["é"], permissions

    # End to end: mixed-tag duplicates pass request schema validation
    # (uniqueItems is likewise encoding-aware) but must not reach the
    # emitted candidate, which must itself satisfy uniqueItems.
    snap = snapshot
    req = request.merge(
      "task_constraints" => ["é", "é".dup.force_encoding(Encoding::ASCII_8BIT)]
    )
    result = wire.propose(
      issue: snap.issues.first, request: req, registry: registry, snapshot: snap
    )
    assert_nil result.failure_code
    # The registry default constraint merges in; the request's two
    # same-byte entries dedupe to one.
    assert_equal ["Do not change public interfaces.", "é"],
                 result.candidate["task"]["constraints"]
  end
end
