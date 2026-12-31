# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "digest"

class TestGitHubMapping < Minitest::Test
  FIXTURES = File.expand_path("fixtures/github", __dir__)

  REPO_DAN = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "R_kgDOWRKngA").freeze
  REPO_DAN_FULL_NAME = "ttbc-dev/dan"

  Mapping = Dan::Adapters::GitHub::Mapping

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, "#{name}.json")))
  end

  def graphql_issue(name, key = :issue)
    fixture(name)["data"]["repository"][key.to_s]
  end

  def snapshot_for(issues, coverage: nil, scope: [REPO_DAN])
    coverage ||= { "issues" => "complete", "dependencies" => "complete", "in_flight" => "complete" }
    complete = coverage.values.all? { |mark| mark == "complete" }
    {
      "schema" => "dan.snapshot/v1",
      "observed_at" => "2026-12-21T12:00:00Z",
      "source" => { "adapter" => "github", "version" => "1" },
      "scope" => scope.map { |repo| { "host" => repo.host, "repository" => repo.repository } },
      "complete" => complete,
      "issues" => issues,
      "dependencies" => [],
      "coverage" => coverage
    }
  end

  def mapped_issue(name, in_flight: nil)
    result = Mapping.issue_facts(fixture(name), repository: REPO_DAN, in_flight: in_flight)
    assert result.ok?, "#{name} did not map: #{result.failure_code} #{result.detail}"
    result.value
  end

  def decoded_snapshot(issues, coverage: nil)
    doc = snapshot_for(issues, coverage: coverage)
    assert_empty Dan::Schema.check_ref("dan.snapshot/v1", doc)
    Dan::Domain::Loader.snapshot(doc)
  end

  # INV-001 / INV-002 / INV-008: a recorded REST issue payload maps to
  # observedIssue facts that validate against the frozen snapshot schema
  # and decode into a bound Domain::Issue.
  def test_issue_payload_maps_to_schema_valid_snapshot_facts
    payload = fixture("rest-issue")
    result = Mapping.issue_facts(payload, repository: REPO_DAN)
    assert result.ok?
    facts = result.value

    assert_equal "I_kwDOWRKngM8AAAABpqQH2w", facts["issue"]
    assert_equal 13, facts["display_number"]
    assert_equal "2026-12-18T15:27:17Z", facts["revision"]
    assert_equal payload["title"], facts["title"]
    assert_equal payload["body"], facts["body"]
    assert_equal %w[enhancement priority:P1], facts["labels"]
    assert_equal "M2 — Live GitHub and CLI", facts["milestone"]
    assert_equal "open", facts["state"]
    assert_nil facts["state_reason"]
    assert_equal payload["created_at"], facts["created_at"]
    assert_equal payload["updated_at"], facts["updated_at"]
    assert_nil facts["in_flight"]

    snapshot = decoded_snapshot([facts])
    issue = snapshot.issues.first
    assert_equal "I_kwDOWRKngM8AAAABpqQH2w", issue.identity.issue
    assert_equal REPO_DAN, issue.identity.repository
    assert_predicate issue, :proposal_bound?
    assert_equal [:in_flight], issue.missing_facts
  end

  # INV-006: PR payloads share the issue number namespace and are rejected
  # as not-an-issue; the recorded GraphQL boundary response is NOT_FOUND.
  def test_pull_request_payload_is_rejected_as_not_an_issue
    [fixture("rest-pr-payload"), fixture("rest-pr-merged-1")].each do |payload|
      assert payload.key?("pull_request")
      result = Mapping.issue_facts(payload, repository: REPO_DAN)
      refute result.ok?
      assert_equal "invalid_request", result.failure_code
      assert_equal "not_an_issue", result.detail
      assert_nil result.value
    end

    # INV-027: a PR node id is rejected even without the `pull_request`
    # marker key — a PR-shaped payload is never emitted as an issue fact.
    pr_node = fixture("rest-issue").merge("node_id" => "PR_kwDOWRKngM8AAAABYn35SA")
    refute pr_node.key?("pull_request")
    result = Mapping.issue_facts(pr_node, repository: REPO_DAN)
    refute result.ok?
    assert_equal "not_an_issue", result.detail

    # A PR node id classifies as not_an_issue even when the remaining
    # identity fields are missing — a PR-shaped payload is never an issue,
    # so the failure vocabulary reports invalid_request rather than a
    # retryable source_unavailable/missing_identity.
    ["number", nil].each do |number|
      broken = pr_node.merge("number" => number)
      result = Mapping.issue_facts(broken, repository: REPO_DAN)
      refute result.ok?
      assert_equal "invalid_request", result.failure_code
      assert_equal "not_an_issue", result.detail
    end

    boundary = fixture("graphql-pr-number-boundary")
    assert_includes boundary["errors"].map { |error| error["type"] }, "NOT_FOUND"
    assert_equal Mapping::FAILURE_SOURCE, Mapping.read_failure(404)
  end

  # INV-001: out-of-bounds, wrong-typed and malformed payloads fail closed;
  # no partial fabricated facts are returned.
  def test_out_of_bounds_and_malformed_payloads_fail_closed
    base = fixture("rest-issue")
    cases = {
      "title_unrepresentable" => base.merge("title" => "t" * 1025),
      "body_unrepresentable" => base.merge("body" => "b" * 262_145),
      "labels_unrepresentable" => base.merge("labels" => Array.new(65) { |i| { "name" => "l#{i}" } }),
      "milestone_unrepresentable" => base.merge("milestone" => { "title" => "m" * 513 }),
      "unknown_state" => base.merge("state" => "merged"),
      "malformed_timestamp" => base.merge("updated_at" => "2026-12-18 15:27:17"),
      "missing_identity" => base.reject { |key, _| key == "node_id" }
    }
    cases.each do |detail, payload|
      result = Mapping.issue_facts(payload, repository: REPO_DAN)
      refute result.ok?, "#{detail} should fail"
      assert_equal "source_unavailable", result.failure_code, detail
      assert_equal detail, result.detail, detail
      assert_nil result.value, detail
    end

    # A control character forbidden by boundedText and an oversized label.
    control = Mapping.issue_facts(base.merge("title" => "bad\u0001title"), repository: REPO_DAN)
    assert_equal "title_unrepresentable", control.detail
    label = Mapping.issue_facts(
      base.merge("labels" => [{ "name" => "x" * 257 }]), repository: REPO_DAN
    )
    assert_equal "labels_unrepresentable", label.detail

    # A non-Hash payload and a repository outside github.com fail closed.
    assert_equal "payload_not_object", Mapping.issue_facts(nil, repository: REPO_DAN).detail
    other_host = Dan::Domain::RepositoryRef.new(host: "gitlab.example", repository: "R_1").freeze
    assert_equal "repository_outside_scope",
                 Mapping.issue_facts(base, repository: other_host).detail

    # Numbers above the snapshot bound (2^64-1) fail closed like any other
    # out-of-bounds value.
    assert_equal "missing_identity",
                 Mapping.issue_facts(base.merge("number" => 18_446_744_073_709_551_616),
                                     repository: REPO_DAN).detail

    # Regex-shaped but calendar-invalid timestamps do not map: the schema
    # validator requires a real normalized-UTC RFC3339 date-time.
    %w[2026-13-45T99:99:99Z 2023-02-29T00:00:00Z 2026-12-18T24:00:00Z
       2026-12-18T15:27:60Z].each do |bad|
      result = Mapping.issue_facts(base.merge("updated_at" => bad), repository: REPO_DAN)
      assert_equal "malformed_timestamp", result.detail, bad
    end
    leap = Mapping.issue_facts(base.merge("updated_at" => "2024-02-29T00:00:00Z"),
                               repository: REPO_DAN)
    assert leap.ok?, "2024-02-29 is a real date"
  end

  # INV-002 / INV-005 (shadow f8a933eb): wire strings tagged with a
  # non-ASCII-compatible encoding (UTF-16LE) or carrying invalid UTF-8
  # bytes fail closed with the grammar's fixed failure detail instead of
  # raising Encoding::CompatibilityError or an invalid-byte ArgumentError;
  # accepted values are emitted as normalized UTF-8 strings.
  def test_foreign_tagged_wire_strings_fail_closed
    base = fixture("rest-issue")
    utf16 = "x".encode(Encoding::UTF_16LE)
    bad_binary = ("x" + 0xFF.chr).b

    # The id and text-fact grammars.
    {
      "node_id" => "missing_identity",
      "title" => "title_unrepresentable",
      "body" => "body_unrepresentable",
      "updated_at" => "malformed_timestamp",
      "state" => "unknown_state",
      "state_reason" => "malformed_state_reason"
    }.each do |key, detail|
      [utf16, bad_binary].each do |tagged|
        result = Mapping.issue_facts(base.merge(key => tagged), repository: REPO_DAN)
        refute result.ok?, "#{key} #{tagged.encoding}"
        assert_equal detail, result.detail, "#{key} #{tagged.encoding}"
      end
    end
    assert_equal "labels_unrepresentable",
                 Mapping.issue_facts(base.merge("labels" => [{ "name" => utf16 }]),
                                     repository: REPO_DAN).detail
    assert_equal "milestone_unrepresentable",
                 Mapping.issue_facts(base.merge("milestone" => { "title" => utf16 }),
                                     repository: REPO_DAN).detail

    # A binary-tagged ASCII id is accepted and emitted normalized UTF-8.
    ok = Mapping.issue_facts(base.merge("node_id" => "I_binary".b), repository: REPO_DAN)
    assert ok.ok?
    assert_equal "I_binary", ok.value["issue"]
    assert_equal Encoding::UTF_8, ok.value["issue"].encoding

    # A binary-tagged accepted enum value is emitted normalized UTF-8 too —
    # the original wire string must not cross the mapping boundary.
    ok = Mapping.issue_facts(base.merge("state" => "closed".b), repository: REPO_DAN)
    assert ok.ok?
    assert_equal "closed", ok.value["state"]
    assert_equal Encoding::UTF_8, ok.value["state"].encoding

    # valid_id? never raises on a foreign tag.
    refute Mapping.valid_id?(utf16)
    refute Mapping.valid_id?(bad_binary)
    assert Mapping.valid_id?("ok".b)

    # Caller-supplied in_flight facts: ids are normalized before the
    # duplicate check and before emission, so refs equal modulo encoding
    # tag are duplicates and accepted facts carry only UTF-8 strings.
    dup = Mapping.issue_facts(
      base, repository: REPO_DAN,
      in_flight: [
        { "kind" => "pull_request", "ref" => "PR_é", "state" => "open" },
        { "kind" => "pull_request", "ref" => "PR_é".b, "state" => "open" }
      ]
    )
    refute dup.ok?
    assert_equal "in_flight_invalid", dup.detail

    accepted = Mapping.issue_facts(
      base, repository: REPO_DAN,
      in_flight: [{ "kind" => "pull_request".b, "ref" => "PR_2".b, "state" => "open".b }]
    )
    assert accepted.ok?
    fact = accepted.value["in_flight"].first
    assert_equal({ "kind" => "pull_request", "ref" => "PR_2", "state" => "open" }, fact)
    assert_equal Encoding::UTF_8, fact["kind"].encoding
    assert_equal Encoding::UTF_8, fact["ref"].encoding
    assert_equal Encoding::UTF_8, fact["state"].encoding

    # repository_url extraction used by the native dependency reads.
    utf16_url = "https://api.github.com/repos/ttbc-dev/dan".encode(Encoding::UTF_16LE)
    assert_nil Mapping.repository_full_name(utf16_url)
    assert_nil Mapping.repository_full_name(bad_binary)
    assert_equal REPO_DAN_FULL_NAME,
                 Mapping.repository_full_name("https://api.github.com/repos/ttbc-dev/dan".b)

    # Native dependency item node ids.
    source = Dan::Domain::IssueIdentity.new(repository: REPO_DAN, issue: "I_src")
    item = { "node_id" => utf16, "number" => 1,
             "repository_url" => "https://api.github.com/repos/ttbc-dev/dan" }
    refs = Mapping.native_refs(
      blocked_by: [item], source: source,
      scope_by_full_name: { REPO_DAN_FULL_NAME => REPO_DAN.repository }
    )
    assert_equal "malformed_dependency", refs.detail
    blocking = Mapping.native_blocking_refs(
      blocking: [item], target: source, target_number: 16,
      target_full_name: REPO_DAN_FULL_NAME,
      scope_by_full_name: { REPO_DAN_FULL_NAME => REPO_DAN.repository }
    )
    assert_equal "malformed_dependency", blocking.detail

    # A foreign-tagged caller-contract argument fails closed too.
    bad_target = Mapping.native_blocking_refs(
      blocking: [], target: source, target_number: 16,
      target_full_name: REPO_DAN_FULL_NAME.encode(Encoding::UTF_16LE),
      scope_by_full_name: { REPO_DAN_FULL_NAME => REPO_DAN.repository }
    )
    assert_equal "malformed_target", bad_target.detail

    # Association node refs.
    assoc = Mapping.in_flight_facts(closing: [{ "id" => utf16 }])
    refute assoc.ok?
    assert_equal "malformed_association", assoc.detail
  end

  # INV-001 (shadow 2637ef4f): identity strings crossing the mapping
  # boundary are emitted only in their normalized UTF-8 form — a
  # binary-tagged host, source identity or scope repo id must not carry
  # its foreign tag into emitted facts, and a scope value outside the id
  # grammar fails malformed_scope instead of emitting a malformed
  # identity.
  def test_identities_crossing_the_boundary_are_normalized_utf8
    tagged_repo = Dan::Domain::RepositoryRef.new(host: "github.com".b,
                                               repository: REPO_DAN.repository)
    facts = Mapping.issue_facts(fixture("rest-issue"), repository: tagged_repo)
    assert facts.ok?
    assert_equal "github.com", facts.value["repository"]["host"]
    assert_equal Encoding::UTF_8, facts.value["repository"]["host"].encoding

    tagged_source = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(
        host: "github.com".b, repository: REPO_DAN.repository.b
      ),
      issue: "I_src".b
    )
    item = { "node_id" => "I_1", "number" => 1,
             "repository_url" => "https://api.github.com/repos/ttbc-dev/dan" }
    refs = Mapping.native_refs(
      blocked_by: [item], source: tagged_source,
      scope_by_full_name: { REPO_DAN_FULL_NAME => REPO_DAN.repository.b }
    )
    assert refs.ok?
    ref = refs.value.first
    assert_equal Encoding::UTF_8, ref.source.repository.repository.encoding
    assert_equal Encoding::UTF_8, ref.source.issue.encoding
    assert_equal Encoding::UTF_8, ref.repository.encoding

    tagged_target = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(
        host: "github.com".b, repository: REPO_DAN.repository.b
      ),
      issue: "I_tgt".b
    )
    blocking = Mapping.native_blocking_refs(
      blocking: [item], target: tagged_target, target_number: 16,
      target_full_name: REPO_DAN_FULL_NAME,
      scope_by_full_name: { REPO_DAN_FULL_NAME => REPO_DAN.repository.b }
    )
    assert blocking.ok?
    assert_equal Encoding::UTF_8, blocking.value["refs"].first.repository.encoding
    assert_equal Encoding::UTF_8, blocking.value["sources"].first["repository"].encoding

    # A scope entry outside the id grammar is a caller-contract
    # violation — it must not emit a malformed repository id.
    [123, "", ("x" + 0xFF.chr).b].each do |bad|
      assert_equal "malformed_scope",
                   Mapping.native_refs(blocked_by: [], source: tagged_source,
                                       scope_by_full_name: { REPO_DAN_FULL_NAME => bad }).detail
      assert_equal "malformed_scope",
                   Mapping.native_blocking_refs(blocking: [], target: tagged_target,
                                                target_number: 16, target_full_name: REPO_DAN_FULL_NAME,
                                                scope_by_full_name: { REPO_DAN_FULL_NAME => bad }).detail
    end

    # Two authorized names equal modulo ASCII case resolve the same
    # item to different ids — ambiguous, so fail malformed_scope instead
    # of silently keeping the later entry.
    colliding = { "a/B" => "R_1", "A/b" => "R_2" }
    assert_equal "malformed_scope",
                 Mapping.native_refs(blocked_by: [], source: tagged_source,
                                     scope_by_full_name: colliding).detail
    assert_equal "malformed_scope",
                 Mapping.native_blocking_refs(blocking: [], target: tagged_target,
                                              target_number: 16, target_full_name: "a/b",
                                              scope_by_full_name: colliding).detail
  end

  # INV-002: GitHub returns body null for an observed empty body, so null
  # maps to "" (digest over title + LF), while absent fields stay nil
  # (unobserved) and are never coerced to false or [].
  def test_null_body_is_observed_empty_while_missing_facts_stay_nil
    empty_body = Mapping.issue_facts(fixture("rest-issue-empty-body"), repository: REPO_DAN)
    assert empty_body.ok?
    facts = empty_body.value
    assert_equal "", facts["body"]
    assert_equal "closed", facts["state"]
    assert_equal "completed", facts["state_reason"]
    assert_equal Digest::SHA256.hexdigest("s1-issue-v1:" + facts["title"] + "\n"), facts["content_digest"]

    stripped = Mapping.issue_facts(
      { "node_id" => "I_kwDOWRKngM8AAAABpqQH2w", "number" => 13 }, repository: REPO_DAN
    )
    assert stripped.ok?
    value = stripped.value
    %w[title body labels milestone state state_reason created_at updated_at revision content_digest in_flight].each do |key|
      assert_nil value[key], "#{key} must stay nil (unobserved)"
    end
    refute_equal false, value["labels"]
    refute_equal [], value["labels"]

    snapshot = decoded_snapshot([value])
    issue = snapshot.issues.first
    refute_predicate issue, :proposal_bound?
    %i[revision content_digest title body labels state created_at updated_at in_flight].each do |fact|
      assert_includes issue.missing_facts, fact
    end
  end

  # INV-003: closing-linked and cross-referenced PRs map to deduplicated,
  # sorted InFlightFact values; issue sources are not work associations.
  def test_pull_request_associations_map_to_in_flight_facts
    issue = graphql_issue("graphql-associations")
    closing = issue["closedByPullRequestsReferences"]["nodes"]
    cross = issue["timelineItems"]["nodes"]

    result = Mapping.in_flight_facts(closing: closing, cross: cross)
    assert result.ok?
    facts = result.value

    assert_equal 3, facts.length
    assert_equal facts.sort_by { |fact| [fact["ref"], fact["state"].to_s] }, facts
    assert(facts.all? { |fact| fact["kind"] == "pull_request" })

    by_ref = facts.to_h { |fact| [fact["ref"], fact["state"]] }
    # PR #35 (open) appears in both surfaces and collapses to one fact.
    assert_equal "open", by_ref["PR_kwDOWRKngM8AAAABYn35SA"]
    # PR #33 merged, PR #40 open; cross-referenced issues #12/#13/#23 are ignored.
    assert_equal "merged", by_ref["PR_kwDOWRKngM8AAAABYnaCkA"]
    assert_equal "open", by_ref["PR_kwDOWRKngM8AAAABYpI_yg"]
    assert_equal 3, by_ref.length

    # The mapped facts drive the frozen availability fold: an open PR
    # blocks, a merged-only set does not.
    blocked = decoded_snapshot([mapped_issue("rest-issue", in_flight: facts)])
    assessment = Dan::Availability.evaluate(blocked.issues.first, coverage: blocked.coverage)
    assert_equal :blocked, assessment.result
    assert_includes assessment.reasons, "active_in_flight"

    merged_only = facts.select { |fact| fact["state"] == "merged" }
    quiet = decoded_snapshot([mapped_issue("rest-issue", in_flight: merged_only)])
    quiet_assessment = Dan::Availability.evaluate(quiet.issues.first, coverage: quiet.coverage)
    assert_equal :available, quiet_assessment.result
  end

  # INV-003: draft and unknown/conflicting states fail closed; cross-repo
  # associations keep their inline state without fetching the foreign repo.
  def test_association_states_and_conflicts_fail_closed
    draft = Mapping.in_flight_facts(
      closing: [{ "id" => "PR_draft", "state" => "OPEN", "isDraft" => true, "merged" => false }]
    )
    assert_equal "draft", draft.value.first["state"]

    closed = Mapping.in_flight_facts(
      closing: [{ "id" => "PR_closed", "state" => "CLOSED", "isDraft" => false, "merged" => false }]
    )
    assert_equal "closed", closed.value.first["state"]

    # Two surfaces disagreeing on a known state become nil (UNKNOWN).
    conflict = Mapping.in_flight_facts(
      closing: [{ "id" => "PR_x", "state" => "OPEN", "isDraft" => false, "merged" => false }],
      cross: [{ "source" => { "__typename" => "PullRequest", "id" => "PR_x", "state" => "MERGED", "merged" => true } }]
    )
    assert_equal [{ "kind" => "pull_request", "ref" => "PR_x", "state" => nil }], conflict.value

    # A conflict is sticky: once two known states disagree the merged
    # state stays nil — a later observation cannot erase the conflict and
    # turn contested work into a known inactive fact.
    sticky = Mapping.in_flight_facts(
      closing: [
        { "id" => "PR_x", "state" => "OPEN", "isDraft" => false, "merged" => false },
        { "id" => "PR_x", "state" => "CLOSED", "isDraft" => false, "merged" => false }
      ],
      cross: [{ "source" => { "__typename" => "PullRequest", "id" => "PR_x",
                              "state" => "CLOSED", "merged" => false } }]
    )
    assert_equal [{ "kind" => "pull_request", "ref" => "PR_x", "state" => nil }], sticky.value

    # A known state beats a nil observation of the same PR.
    known_wins = Mapping.in_flight_facts(
      closing: [{ "id" => "PR_y", "state" => "WEIRD", "isDraft" => false, "merged" => false }],
      cross: [{ "source" => { "__typename" => "PullRequest", "id" => "PR_y", "state" => "OPEN", "isDraft" => false } }]
    )
    assert_equal "open", known_wins.value.first["state"]

    unknown = Mapping.in_flight_facts(
      closing: [{ "id" => "PR_z", "state" => "UNKNOWN_STATE", "isDraft" => false, "merged" => false }]
    )
    assert_nil unknown.value.first["state"]
    assert_nil Mapping.pull_request_state("SOMETHING_ELSE")

    # Unobserved surfaces stay unobserved (nil), never an empty list.
    assert_nil Mapping.in_flight_facts.value
    assert_equal "source_unavailable", Mapping.in_flight_facts(closing: "bogus").failure_code
    assert_equal "source_unavailable",
                 Mapping.in_flight_facts(closing: [{ "state" => "OPEN" }]).failure_code

    # Cross-repository association: inline state is mapped; the foreign
    # repository is never fetched (fixture keeps only the sanitized owner).
    cross_repo = graphql_issue("graphql-cross-repo-association", :issue)
    cross_result = Mapping.in_flight_facts(cross: cross_repo["timelineItems"]["nodes"])
    assert cross_result.ok?
    foreign = cross_result.value.find { |fact| fact["ref"] == "PR_kwDOUUYYZs8AAAABYaAOnw" }
    refute_nil foreign
    assert_equal "open", foreign["state"]
  end

  # INV-019: a caller-supplied in_flight that is not an inFlight-shaped
  # fact list fails closed instead of reaching a successful snapshot
  # verbatim (the dan.snapshot/v1 in_flight bound is 32 facts).
  def test_malformed_in_flight_argument_fails_closed
    fact = { "kind" => "pull_request", "ref" => "PR_x", "state" => "open" }
    bad = {
      "non-Array" => "facts",
      "non-Hash element" => ["x"],
      "missing key" => [{ "kind" => "pull_request", "ref" => "PR_x" }],
      "extra key" => [fact.merge("extra" => 1)],
      "invalid kind" => [fact.merge("kind" => 1)],
      "mixed key types" => [{ :kind => "pull_request", "ref" => "PR_x", "state" => nil }],
      "invalid ref" => [fact.merge("ref" => nil)],
      "invalid state" => [fact.merge("state" => 42)],
      "duplicate ref" => [fact, fact.merge("state" => "merged")],
      "above bound" => Array.new(33) { fact },
    }
    bad.each do |label, in_flight|
      result = Mapping.issue_facts(fixture("rest-issue"), repository: REPO_DAN, in_flight: in_flight)
      refute result.ok?, "#{label}: malformed in_flight unexpectedly accepted"
      assert_equal "invalid_request", result.failure_code, label
    end
    assert_equal "in_flight_above_bound",
                 Mapping.issue_facts(fixture("rest-issue"), repository: REPO_DAN,
                                     in_flight: bad["above bound"]).detail
  end

  # INV-003 (bound): more than the snapshot maxItems (32) of distinct PR
  # associations fails closed instead of emitting a schema-invalid array.
  def test_in_flight_facts_enforces_snapshot_bound
    nodes = (1..33).map { |i| { "id" => "PR_#{i}", "state" => "OPEN" } }
    result = Mapping.in_flight_facts(closing: nodes)
    refute result.ok?
    assert_equal "in_flight_above_bound", result.detail

    at_bound = Mapping.in_flight_facts(closing: nodes.first(32))
    assert at_bound.ok?
    assert_equal 32, at_bound.value.size
  end

  # INV-003 / INV-004: an unread or failed association surface is paired
  # with unknown/incomplete coverage by association_observation, so the
  # facts can never look completely observed and availability stays
  # UNKNOWN.
  def test_unread_association_surface_pairs_facts_with_unknown_coverage
    merged = [{ "id" => "PR_merged", "state" => "MERGED", "isDraft" => false, "merged" => true }]
    observation = Mapping.association_observation(
      closing: merged, cross: nil, closing_coverage: :complete, timeline_coverage: :unknown
    )
    assert observation.ok?
    assert_equal :unknown, observation.value["coverage"]
    assert_equal [{ "kind" => "pull_request", "ref" => "PR_merged", "state" => "merged" }],
                 observation.value["in_flight"]

    issue = mapped_issue("rest-issue", in_flight: observation.value["in_flight"])
    snapshot = decoded_snapshot(
      [issue],
      coverage: {
        "issues" => "complete", "dependencies" => "complete",
        "in_flight" => observation.value["coverage"].to_s
      }
    )
    assessment = Dan::Availability.evaluate(snapshot.issues.first, coverage: snapshot.coverage)
    assert_equal :unknown, assessment.result
    assert_includes assessment.reasons, "in_flight_coverage_incomplete"

    # Both surfaces complete: the same facts now yield AVAILABLE.
    complete = Mapping.association_observation(
      closing: merged, cross: [], closing_coverage: :complete, timeline_coverage: :complete
    )
    assert_equal :complete, complete.value["coverage"]
    snapshot = decoded_snapshot(
      [mapped_issue("rest-issue", in_flight: complete.value["in_flight"])],
      coverage: { "issues" => "complete", "dependencies" => "complete", "in_flight" => "complete" }
    )
    assert_equal :available, Dan::Availability.evaluate(snapshot.issues.first, coverage: snapshot.coverage).result

    # Neither surface attempted: in_flight stays nil (unobserved).
    unobserved = Mapping.association_observation(
      closing: nil, cross: nil, closing_coverage: :unknown, timeline_coverage: :unknown
    )
    assert unobserved.ok?
    assert_nil unobserved.value["in_flight"]
    assert_equal :unknown, unobserved.value["coverage"]
  end

  # INV-003: the REST timeline cross-referenced event shape (source.issue
  # with pull_request.merged_at and draft) maps to the same InFlightFact
  # vocabulary as the GraphQL shape.
  def test_rest_timeline_associations_map_like_graphql
    events = fixture("rest-timeline-cross-referenced")["events"]
    result = Mapping.in_flight_facts(cross: events)
    assert result.ok?
    by_ref = result.value.to_h { |fact| [fact["ref"], fact["state"]] }
    assert_equal 3, by_ref.length
    # PR #33 merged (state closed + pull_request.merged_at set), PR #35 and
    # PR #40 open; the cross-referenced issues #12/#13/#23 are ignored.
    assert_equal "merged", by_ref["PR_kwDOWRKngM8AAAABYnaCkA"]
    assert_equal "open", by_ref["PR_kwDOWRKngM8AAAABYn35SA"]
    assert_equal "open", by_ref["PR_kwDOWRKngM8AAAABYpI_yg"]

    draft_event = {
      "event" => "cross-referenced",
      "source" => {
        "issue" => {
          "node_id" => "PR_draft", "state" => "open", "draft" => true,
          "pull_request" => { "merged_at" => nil }
        }
      }
    }
    draft = Mapping.in_flight_facts(cross: [draft_event])
    assert_equal [{ "kind" => "pull_request", "ref" => "PR_draft", "state" => "draft" }], draft.value
  end

  # INV-010: a nil (unattempted) association surface paired with a
  # complete coverage mark is a caller-contract violation — facts that
  # omit a whole surface can never be read as completely observed.
  def test_unattempted_surface_with_complete_coverage_fails_closed
    merged = [{ "id" => "PR_merged", "state" => "MERGED", "isDraft" => false, "merged" => true }]

    bad_cross = Mapping.association_observation(
      closing: merged, cross: nil, closing_coverage: :complete, timeline_coverage: :complete
    )
    refute bad_cross.ok?
    assert_equal "inconsistent_coverage", bad_cross.detail

    bad_closing = Mapping.association_observation(
      closing: nil, cross: [], closing_coverage: :complete, timeline_coverage: :complete
    )
    refute bad_closing.ok?
    assert_equal "inconsistent_coverage", bad_closing.detail

    # Honest marks stay valid: nil + incomplete is a failed read, nil +
    # unknown is unattempted.
    failed_read = Mapping.association_observation(
      closing: merged, cross: nil, closing_coverage: :complete, timeline_coverage: :incomplete
    )
    assert failed_read.ok?
    assert_equal :incomplete, failed_read.value["coverage"]
  end

  # INV-011: a malformed cross-referenced event (missing or non-object
  # source, or a source matching neither wire shape) fails closed instead
  # of silently dropping the event into an observed fact list.
  def test_malformed_cross_referenced_event_fails_closed
    malformed = [
      {},
      { "source" => nil },
      { "source" => "PR_kwDOWRKngM8" },
      { "source" => {} },
      { "source" => { "issue" => "not-an-object" } },
      { "source" => { "issue" => { "pull_request" => "not-an-object" } } },
      { "source" => { "__typename" => nil } },
      { "source" => { "__typename" => 123 } },
      { "source" => { "__typename" => "FutureType", "id" => "X_1" } },
      # A hybrid shape: an off-contract __typename must not reach the REST
      # issue branch as a valid PR fact.
      {
        "source" => {
          "__typename" => "FutureType",
          "issue" => { "node_id" => "PR_x", "pull_request" => { "merged_at" => nil } }
        }
      },
    ]
    malformed.each do |event|
      result = Mapping.in_flight_facts(cross: [event])
      refute result.ok?, event.inspect
      assert_equal "malformed_association", result.detail, event.inspect
    end

    # Legitimate non-PR sources still map to no fact: REST issue with
    # null pull_request, GraphQL Issue source.
    rest_issue_event = {
      "event" => "cross-referenced",
      "source" => { "issue" => { "node_id" => "I_x", "number" => 1, "pull_request" => nil } }
    }
    graphql_issue_event = { "source" => { "__typename" => "Issue", "id" => "I_x" } }
    assert_equal [], Mapping.in_flight_facts(cross: [rest_issue_event]).value
    assert_equal [], Mapping.in_flight_facts(cross: [graphql_issue_event]).value
  end

  # INV-004: coverage is complete only when every page succeeded and the
  # last page reported no next page.
  def test_coverage_is_complete_only_when_all_pages_succeeded
    assert_equal :complete, Mapping.read_coverage(fetched: true, complete: true, failed: false)
    assert_equal :incomplete, Mapping.read_coverage(fetched: true, complete: false, failed: false)
    assert_equal :incomplete, Mapping.read_coverage(fetched: true, complete: true, failed: true)
    assert_equal :unknown, Mapping.read_coverage(fetched: false, complete: false, failed: false)

    assert_equal :complete, Mapping.association_coverage(closing: :complete, timeline: :complete)
    assert_equal :incomplete, Mapping.association_coverage(closing: :complete, timeline: :incomplete)
    assert_equal :incomplete, Mapping.association_coverage(closing: :incomplete, timeline: :complete)
    assert_equal :unknown, Mapping.association_coverage(closing: :complete, timeline: :unknown)
    assert_equal :unknown, Mapping.association_coverage(closing: :unknown, timeline: :unknown)

    # Recorded pagination evidence: REST Link rel="next" carries a cursor
    # and GraphQL pageInfo reports hasNextPage with an endCursor.
    pagination = fixture("pagination")
    link = pagination["rest_headers"].find { |line| line.start_with?("Link:") }
    assert_includes link, 'rel="next"'
    assert_includes link, "after="
    assert_equal true, pagination["graphql_page_info"]["hasNextPage"]
    refute_nil pagination["graphql_page_info"]["endCursor"]

    # A failed association read never yields an empty facts array: the
    # coverage mark is not complete, so availability stays UNKNOWN.
    issue = mapped_issue("rest-issue", in_flight: [])
    snapshot = decoded_snapshot(
      [issue],
      coverage: { "issues" => "complete", "dependencies" => "complete", "in_flight" => "incomplete" }
    )
    assessment = Dan::Availability.evaluate(snapshot.issues.first, coverage: snapshot.coverage)
    assert_equal :unknown, assessment.result
    assert_includes assessment.reasons, "in_flight_coverage_incomplete"
  end

  # INV-005: read failures classify into the frozen failure vocabulary and
  # never look like an empty observation.
  def test_read_failures_classify_into_failure_vocabulary
    assert_equal "authentication_failed", Mapping.read_failure(401)
    assert_equal "invalid_request", Mapping.read_failure(422)
    [403, 429, 404, 410, 301, 500, 503, :network, :timeout].each do |status|
      assert_equal "source_unavailable", Mapping.read_failure(status), status.to_s
    end

    errors = fixture("rest-errors")
    assert_equal 401, errors["401"]["status"]
    assert_equal "Bad credentials", errors["401"]["body"]["message"]
    assert_equal 404, errors["404"]["status"]
    assert_equal "Not Found", errors["404"]["body"]["message"]
    assert_equal "authentication_failed", Mapping.read_failure(errors["401"]["status"])
    assert_equal "source_unavailable", Mapping.read_failure(errors["404"]["status"])

    # The live dependency endpoints returned an observed empty array, which
    # is distinct from a failed read.
    deps = fixture("rest-dependencies")
    assert_equal [], deps["blocked_by"]
    assert_equal [], deps["blocking"]
    failed = Mapping.native_refs(blocked_by: nil, source: nil, scope_by_full_name: {})
    refute failed.ok?
    assert_equal "source_unavailable", failed.failure_code
  end

  # INV-006: cross-repository targets resolve only through the authorized
  # scope; out-of-scope targets keep the full name and become unresolved
  # edges without widening scope.
  def test_repository_boundary_rejects_pr_numbers_and_unscoped_targets
    source_issue = mapped_issue("rest-issue-16")
    source = Dan::Domain::IssueIdentity.new(
      repository: REPO_DAN, issue: source_issue["issue"]
    )
    blocked_by = fixture("native-dependencies")["blocked_by"]
    scope_by_full_name = { REPO_DAN_FULL_NAME => REPO_DAN.repository }

    result = Mapping.native_refs(blocked_by: blocked_by, source: source, scope_by_full_name: scope_by_full_name)
    assert result.ok?
    refs = result.value
    assert_equal 3, refs.length

    in_scope = refs.first
    assert_equal "I_kwDOWRKngM8AAAABpqQG2g", blocked_by.first["node_id"]
    assert_equal "github.com", in_scope.host
    assert_equal REPO_DAN.repository, in_scope.repository
    assert_equal 12, in_scope.number
    assert_equal "ttbc-dev/dan#12", in_scope.raw
    assert_equal source, in_scope.source

    foreign = refs.last
    assert_equal "cli/cli", foreign.repository
    assert_equal 15366, foreign.number
    assert_equal "cli/cli#15366", foreign.raw
    refute_equal REPO_DAN.repository, foreign.repository

    # Extraction over the mapped facts: the foreign target stays an
    # unresolved edge with the raw token; the scope is not widened.
    issues = %w[rest-issue-16 rest-issue-12 rest-issue-23 rest-issue-14 rest-issue-15].map { |name| mapped_issue(name) }
    snapshot = decoded_snapshot(issues)
    policy = Dan::Policy::DependencyPolicy.new(
      strategies: [Dan::Policy::DependencyStrategy.new(type: :github_native, section: nil, absent: nil)],
      completed_state_reasons: ["completed"]
    )
    extraction = Dan::Dependency::Extract.run(
      issues: snapshot.issues, scope: [REPO_DAN], policy: policy, native_refs: refs
    )
    foreign_edge = extraction.edges.find { |edge| edge.target_ref == "cli/cli#15366" }
    refute_nil foreign_edge
    assert_nil foreign_edge.target
    assert_equal "github_native", foreign_edge.origin
    assert_equal 2, extraction.edges.count { |edge| edge.target_ref.nil? }

    # Malformed dependency items fail closed.
    assert_equal "source_unavailable",
                 Mapping.native_refs(blocked_by: [{ "node_id" => "I_1", "number" => 2 }], source: source,
                                     scope_by_full_name: scope_by_full_name).failure_code
    assert_equal "invalid_request",
                 Mapping.native_refs(blocked_by: [], source: "not-an-identity",
                                     scope_by_full_name: scope_by_full_name).failure_code

    # INV-034: a non-GitHub source identity fails closed too — the source
    # is never silently remapped onto the GitHub-native host.
    foreign_source = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(host: "taisan.internal", repository: "t/t"), issue: "I_1"
    )
    foreign = Mapping.native_refs(blocked_by: [], source: foreign_source, scope_by_full_name: scope_by_full_name)
    refute foreign.ok?
    assert_equal "invalid_request", foreign.failure_code
    assert_equal "malformed_source", foreign.detail

    # Host alone is not enough — the identity fields must be well-formed
    # too (same guard issue_facts applies to its repository argument).
    thin_source = Dan::Domain::IssueIdentity.new(
      repository: Dan::Domain::RepositoryRef.new(host: Mapping::HOST, repository: ""), issue: "I_1"
    )
    thin = Mapping.native_refs(blocked_by: [], source: thin_source, scope_by_full_name: scope_by_full_name)
    refute thin.ok?
    assert_equal "malformed_source", thin.detail

    # A dependency number above the snapshot bound fails closed too.
    over_bound = {
      "node_id" => "I_1", "number" => 18_446_744_073_709_551_616,
      "repository_url" => "https://api.github.com/repos/ttbc-dev/dan"
    }
    assert_equal "malformed_dependency",
                 Mapping.native_refs(blocked_by: [over_bound], source: source,
                                     scope_by_full_name: scope_by_full_name).detail
  end

  # INV-002 (shadow a2d6500): a blocked_by item carrying a PR node id is
  # not an issue dependency and fails closed instead of resolving by
  # repository/number.
  def test_native_refs_rejects_pull_request_node_id
    source_issue = mapped_issue("rest-issue-16")
    source = Dan::Domain::IssueIdentity.new(repository: REPO_DAN, issue: source_issue["issue"])
    item = {
      "node_id" => "PR_kwDOWRKngM8AAAABYn35SA", "number" => 12,
      "repository_url" => "https://api.github.com/repos/ttbc-dev/dan"
    }
    result = Mapping.native_refs(
      blocked_by: [item], source: source,
      scope_by_full_name: { REPO_DAN_FULL_NAME => REPO_DAN.repository }
    )
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "malformed_dependency", result.detail
  end

  # INV-016: reverse blocking items map to NativeRefs whose source is the
  # blocking issue and whose target token names the observed issue; the
  # authorized scope match is case-insensitive and out-of-scope items are
  # omitted while in-scope source descriptors retain the display number.
  def test_native_blocking_refs_reverse_edges_and_scope
    target_issue = mapped_issue("rest-issue-16")
    target = Dan::Domain::IssueIdentity.new(repository: REPO_DAN, issue: target_issue["issue"])
    blocking = [
      { "node_id" => "I_12", "number" => 12,
        "repository_url" => "https://api.github.com/repos/TTBC-DEV/DAN" },
      { "node_id" => "I_cli", "number" => 15366,
        "repository_url" => "https://api.github.com/repos/cli/cli" }
    ]
    result = Mapping.native_blocking_refs(
      blocking: blocking, target: target, target_number: 16,
      target_full_name: REPO_DAN_FULL_NAME,
      scope_by_full_name: { REPO_DAN_FULL_NAME => REPO_DAN.repository }
    )
    assert result.ok?
    value = result.value
    assert_equal 1, value["refs"].length
    ref = value["refs"].first
    assert_equal "I_12", ref.source.issue
    assert_equal REPO_DAN.repository, ref.source.repository.repository
    assert_equal "github.com", ref.host
    assert_equal REPO_DAN.repository, ref.repository
    assert_equal 16, ref.number
    assert_equal "ttbc-dev/dan#16", ref.raw
    assert_equal [{ "repository" => REPO_DAN.repository, "issue" => "I_12", "number" => 12 }],
                 value["sources"]

    bad_target = Mapping.native_blocking_refs(
      blocking: blocking, target: target, target_number: 16,
      target_full_name: REPO_DAN_FULL_NAME, scope_by_full_name: {}
    )
    refute bad_target.ok?
    assert_equal "malformed_target", bad_target.detail
    # Caller-contract violations classify as invalid_request, matching the
    # adapter failure taxonomy (docs/github-source-adapter-v1.md).
    assert_equal "invalid_request", bad_target.failure_code

    bad_scope = Mapping.native_blocking_refs(
      blocking: blocking, target: target, target_number: 16,
      target_full_name: REPO_DAN_FULL_NAME, scope_by_full_name: "scope"
    )
    refute bad_scope.ok?
    assert_equal "invalid_request", bad_scope.failure_code
    assert_equal "malformed_scope", bad_scope.detail
  end

  # INV-001 (shadow 088c48df): scope keys and target_full_name must be
  # ASCII before folding — unrestricted downcase folds Unicode
  # lookalikes (Kelvin sign U+212A -> 'k') onto an authorized ASCII key
  # and would let a fold lookalike claim an authorized identity.
  def test_native_blocking_refs_rejects_case_fold_lookalikes
    target_issue = mapped_issue("rest-issue-16")
    target = Dan::Domain::IssueIdentity.new(repository: REPO_DAN, issue: target_issue["issue"])
    blocking = [
      { "node_id" => "I_12", "number" => 12,
        "repository_url" => "https://api.github.com/repos/ttbc-dev/dan" }
    ]

    # "ttbc-dev/dan\k" folds to the authorized "ttbc-dev/dank" key
    # under unrestricted downcase; without the ascii_only? guard the
    # lookalike resolves the scope entry and the call succeeds.
    lookalike_target = Mapping.native_blocking_refs(
      blocking: blocking, target: target, target_number: 16,
      target_full_name: "ttbc-dev/dan\u212A",
      scope_by_full_name: { "ttbc-dev/dank" => REPO_DAN.repository }
    )
    refute lookalike_target.ok?
    assert_equal "malformed_target", lookalike_target.detail

    lookalike_scope = Mapping.native_blocking_refs(
      blocking: blocking, target: target, target_number: 16,
      target_full_name: "ttbc-dev/dank",
      scope_by_full_name: { "ttbc-dev/dan\u212A" => REPO_DAN.repository }
    )
    refute lookalike_scope.ok?
    assert_equal "malformed_scope", lookalike_scope.detail

    # A legitimate case variant still resolves modulo ASCII case.
    variant = Mapping.native_blocking_refs(
      blocking: blocking, target: target, target_number: 16,
      target_full_name: "TTBC-DEV/DANK",
      scope_by_full_name: { "ttbc-dev/dank" => REPO_DAN.repository }
    )
    assert variant.ok?
  end

  # INV-007: native and Markdown reconciliation from recorded payloads —
  # the same prerequisite yields two edges with distinct origins and the
  # same target identity.
  def test_native_and_markdown_reconciliation_fixture
    issues = %w[rest-issue-16 rest-issue-12 rest-issue-14 rest-issue-15 rest-issue-23].map { |name| mapped_issue(name) }
    snapshot = decoded_snapshot(issues)
    source_issue = snapshot.issues.find { |issue| issue.identity.issue == mapped_issue("rest-issue-16")["issue"] }

    scope_by_full_name = { REPO_DAN_FULL_NAME => REPO_DAN.repository }
    refs = Mapping.native_refs(
      blocked_by: fixture("native-dependencies")["blocked_by"],
      source: source_issue.identity,
      scope_by_full_name: scope_by_full_name
    ).value

    policy = Dan::Policy::DependencyPolicy.new(
      strategies: [
        Dan::Policy::DependencyStrategy.new(type: :github_native, section: nil, absent: nil),
        Dan::Policy::DependencyStrategy.new(type: :markdown_section, section: "Dependencies", absent: :unknown)
      ],
      completed_state_reasons: ["completed"]
    )
    extraction = Dan::Dependency::Extract.run(
      issues: snapshot.issues, scope: [REPO_DAN], policy: policy, native_refs: refs
    )

    # #16's recorded body declares #12, #14 and #15 under ## Dependencies;
    # the native read additionally names #12 and #23.
    source_edges = extraction.edges.select { |edge| edge.source == source_issue.identity }
    by_origin = source_edges.group_by(&:origin)
    assert_equal 3, by_origin["github_native"].length
    assert_equal 2, by_origin["github_native"].count { |edge| edge.target_ref.nil? }
    assert_equal 3, by_origin["markdown_section:Dependencies"].length

    # #12 is the same prerequisite through both strategies: two edges with
    # distinct origins and the same resolved target identity.
    twelve = snapshot.issues.find { |issue| issue.identity.issue == mapped_issue("rest-issue-12")["issue"] }
    twelve_edges = source_edges.select { |edge| edge.target == twelve.identity }
    assert_equal %w[github_native markdown_section:Dependencies], twelve_edges.map(&:origin).sort

    # absent: unknown keeps evidence for issues without the section; the
    # source #16 has none.
    assert_empty extraction.unresolved.select { |entry| entry.source == source_issue.identity }
    assert(extraction.unresolved.all? { |entry| entry.reason_code == "section_absent" })
  end

  # INV-008: revision is the validated updated_at and content_digest is the
  # deterministic s1-issue-v1 digest over title, LF and body.
  def test_revision_and_content_digest_mapping
    payload = fixture("rest-issue")
    facts = Mapping.issue_facts(payload, repository: REPO_DAN).value
    assert_equal payload["updated_at"], facts["revision"]
    expected = Digest::SHA256.hexdigest("s1-issue-v1:" + payload["title"] + "\n" + payload["body"])
    assert_equal expected, facts["content_digest"]
    assert_match(/\A[0-9a-f]{64}\z/, facts["content_digest"])
    assert_equal facts, Mapping.issue_facts(payload, repository: REPO_DAN).value

    nil_revision = Mapping.issue_facts(payload.merge("updated_at" => nil), repository: REPO_DAN)
    assert nil_revision.ok?
    assert_nil nil_revision.value["revision"]
    refute_nil nil_revision.value["content_digest"]

    invalid = Mapping.issue_facts(payload.merge("updated_at" => "yesterday"), repository: REPO_DAN)
    refute invalid.ok?
    assert_equal "malformed_timestamp", invalid.detail

    no_body = Mapping.issue_facts(payload.reject { |key, _| key == "body" }, repository: REPO_DAN)
    assert no_body.ok?
    assert_nil no_body.value["content_digest"]
    assert_nil no_body.value["body"]
  end

  # INV-009: completion reasons are retained verbatim and feed the frozen
  # resolver without reinterpretation.
  def test_completion_reasons_are_retained_verbatim
    completed = mapped_issue("rest-issue-empty-body")
    not_planned = mapped_issue("rest-issue-not-planned")
    duplicate = mapped_issue("rest-issue-duplicate")
    assert_equal "completed", completed["state_reason"]
    assert_equal "not_planned", not_planned["state_reason"]
    assert_equal "duplicate", duplicate["state_reason"]

    # GraphQL enum values mirror the REST strings (recorded evidence).
    graphql = fixture("graphql-closed-reasons")["data"]
    assert_equal "COMPLETED", graphql["taisan"]["issue"]["stateReason"]
    assert_equal "NOT_PLANNED", graphql["ruby_mcp"]["issue"]["stateReason"]
    assert_equal "DUPLICATE", graphql["cli"]["issue"]["stateReason"]
    assert_equal %w[completed reopened not_planned duplicate], Mapping::STATE_REASONS
    assert_equal "https://api.github.com/repos/ttbc-dev/ruby-mcp",
                 fixture("rest-issue-not-planned")["repository_url"]
    assert_equal "77286c456ae11c4b5aea0ca881a521873288c7453b2a097d6bd82510d730ba74",
                 Digest::SHA256.file(File.join(FIXTURES, "rest-issue-not-planned.json")).hexdigest
    assert_equal "cf8d652862459e6514a29732020f29cdaadc7464e3eb5f8d8e768c9e0156d686",
                 Digest::SHA256.file(File.join(FIXTURES, "graphql-closed-reasons.json")).hexdigest

    # Downstream resolution: completed resolves, not_planned/duplicate
    # block, an unknown closure reason stays UNKNOWN.
    source = mapped_issue("rest-issue")
    source["state"] = "open"
    source["state_reason"] = nil
    targets = [completed, not_planned, duplicate]
    snapshot = decoded_snapshot([source] + targets)
    policy = Dan::Policy::DependencyPolicy.new(
      strategies: [Dan::Policy::DependencyStrategy.new(type: :markdown_section, section: "Dependencies", absent: :empty)],
      completed_state_reasons: ["completed"]
    )
    doc = snapshot.to_h
    doc["dependencies"] = targets.map do |target|
      {
        "source" => { "repository" => doc["scope"].first, "issue" => source["issue"] },
        "target" => { "repository" => doc["scope"].first, "issue" => target["issue"] },
        "target_ref" => nil,
        "origin" => "github_native"
      }
    end
    resolved_snapshot = Dan::Domain::Loader.snapshot(doc)
    outcome = Dan::Dependency::Resolver.resolve(
      Dan::Domain::IssueIdentity.new(repository: REPO_DAN, issue: source["issue"]),
      resolved_snapshot, policy
    )
    assert_equal :blocked, outcome.result

    # Unknown closure reason (reopened is not a completion reason): UNKNOWN.
    reopened = completed.merge("state_reason" => "reopened")
    doc = snapshot.to_h
    doc["dependencies"] = [{
      "source" => { "repository" => doc["scope"].first, "issue" => source["issue"] },
      "target" => { "repository" => doc["scope"].first, "issue" => reopened["issue"] },
      "target_ref" => nil,
      "origin" => "github_native"
    }]
    doc["issues"] = doc["issues"].map do |issue|
      issue["issue"] == reopened["issue"] ? issue.merge("state_reason" => "reopened") : issue
    end
    reopened_snapshot = Dan::Domain::Loader.snapshot(doc)
    reopened_outcome = Dan::Dependency::Resolver.resolve(
      Dan::Domain::IssueIdentity.new(repository: REPO_DAN, issue: source["issue"]),
      reopened_snapshot, policy
    )
    assert_equal :unknown, reopened_outcome.result
    assert_includes reopened_outcome.reasons, "unknown_closure_reason"
  end

  # INV-010: fixtures are sanitized — no credentials, tokens, auth headers
  # or personal identifiers; every repository owner is either a recorded
  # allowlisted project/public org or the external-owner placeholder.
  def test_fixtures_are_sanitized
    forbidden = [/ghp_/, /github_pat_/, /gho_/, /Authorization:/i, /Bearer\s/i, /token=/i,
                 /avatar_url/, /@users\.noreply/,
                 # Keep this key set in sync with IDENTITY_KEYS in
                 # experiments/github-api/sanitize.py.
                 /"(actor|actors|assignee|assignees|author|avatarUrl|avatar_url|creator|createdBy|editor|email|lastEditedBy|login|mergedBy|merged_by|owner|participants|requestedReviewer|requested_reviewer|requested_reviewers|requested_team|requested_teams|user|users|viewer)":/,
                 # Keep this name set in sync with CREDENTIAL_PARAM in
                 # experiments/github-api/sanitize.py.
                 %r{[?&](?:[a-z0-9_-]+[-_])?(signature|sig|sign|hmac|token|api_?key|key|secret|passwd|password|credentials?|awsaccesskeyid)=(?!redacted\b)[^&\s"'\\()\{\}\[\]<>,;|`]+}i]
    allowed_owners = %w[ttbc-dev cli external-owner]
    owners = []
    Dir[File.join(FIXTURES, "*.json")].each do |path|
      text = File.read(path)
      forbidden.each do |pattern|
        refute_match pattern, text, "#{File.basename(path)} contains forbidden pattern #{pattern.inspect}"
      end
      JSON.parse(text).then { |doc| collect_owners(doc, owners) }
    end
    refute_empty owners
    owners.uniq.each do |owner|
      assert_includes allowed_owners, owner, "fixture leaks non-allowlisted repository owner #{owner.inspect}"
    end
  end

  # INV-035: the static owner backstop scans every locator shape the
  # sanitizer recognizes — http(s) and www-prefixed github.com/<o>/<r>
  # and api.github.com/repos/<o>/<r> — so a transport-spelled foreign
  # owner cannot slip past the allowlist check.
  def test_collect_owners_scans_all_locator_shapes
    doc = {
      "nameWithOwner" => "other-owner/repo",
      "a" => "see http://github.com/http-owner/repo/issues/1",
      "b" => "see http://www.github.com/www-owner/repo",
      "c" => "HTTP://API.GITHUB.COM/REPOS/api-owner/repo".downcase,
      "d" => ["nested https://github.com/nested-owner/repo x"]
    }
    owners = []
    collect_owners(doc, owners)
    assert_equal %w[other-owner http-owner www-owner api-owner nested-owner].sort, owners.uniq.sort
  end

  # INV-032: the credential-param redaction boundary is pinned against the
  # actual CREDENTIAL_PARAM in sanitize.py (exec'd from source, not
  # duplicated): a signed-URL value inside prose stops at the delimiter
  # instead of swallowing it. The committed fixture records the redacted
  # placeholder from the real capture.
  def test_credential_param_redaction_stops_at_prose_delimiters
    assert_match(/signature=redacted/, fixture("rest-pr-payload")["body"])

    script = <<~'PY'
      import re
      src = open("experiments/github-api/sanitize.py").read()
      exec(src[src.index("CREDENTIAL_PARAM = ") : src.index("def scrub_credential_params")])
      assert CREDENTIAL_PARAM.sub(r"\1redacted", "x?sig=abc)y") == "x?sig=redacted)y"
      assert CREDENTIAL_PARAM.sub(r"\1redacted", "x?sig=abc&y=1") == "x?sig=redacted&y=1"
      assert CREDENTIAL_PARAM.sub(r"\1redacted", "x?sig=abc<end") == "x?sig=redacted<end"
      assert CREDENTIAL_PARAM.sub(r"\1redacted", "x?access_token=tok&y=1") == "x?access_token=redacted&y=1"
      assert CREDENTIAL_PARAM.sub(r"\1redacted", "x?key=k)") == "x?key=redacted)"
      assert CREDENTIAL_PARAM.sub(r"\1redacted", "x?X-Amz-Credential=AKIA/2026&y=1") == "x?X-Amz-Credential=redacted&y=1"
      assert CREDENTIAL_PARAM.sub(r"\1redacted", "x?AWSAccessKeyId=AKIAIOSFODNN7EXAMPLE") == "x?AWSAccessKeyId=redacted"
    PY
    system("python3", "-c", script, chdir: File.expand_path("..", __dir__)) ||
      flunk("sanitize.py CREDENTIAL_PARAM delimiter check failed")
  end

  # The verification doc cites these fixtures as live evidence; pin the
  # recorded claims so a re-capture drift is caught (INV-008).
  def test_pull_and_etag_fixtures_match_doc_claims
    pull = fixture("rest-pull-35")
    assert_equal "open", pull["state"]
    assert_equal false, pull["draft"]
    assert_equal false, pull["merged"]
    assert_nil pull["merged_at"]

    etag = fixture("etag-conditional")
    assert_equal 304, etag["if_none_match_status"]
    assert_match(%r{\AW/"}, etag["etag"])

    issue8 = fixture("graphql-issue-8")["data"]["repository"]["issue"]
    assert issue8.key?("lastEditedAt"), "dan#8 capture must request lastEditedAt (verification doc cites it)"
    assert_nil issue8["lastEditedAt"]

    # Doc claim: on ruby-mcp#15 (renamed to aot_mcp#15) lastEditedAt equals closed_at and is one
    # second before updatedAt; historical fixtures keep the pre-rename key/url.
    not_planned = fixture("rest-issue-not-planned")
    ruby15 = fixture("graphql-closed-reasons")["data"]["ruby_mcp"]["issue"]
    assert_equal not_planned["closed_at"], ruby15["lastEditedAt"]
    assert_equal "2026-12-14T08:34:55Z", ruby15["lastEditedAt"]
    assert_equal "2026-12-14T08:34:56Z", ruby15["updatedAt"]

    # Doc claim: dan#12 has closing-linked PR #40 OPEN.
    issue12 = fixture("graphql-issue-12")["data"]["repository"]["issue"]
    assert_equal 12, issue12["number"]
    assert_equal "OPEN", issue12["state"]
    closing12 = issue12["closedByPullRequestsReferences"]["nodes"]
    assert_equal 1, closing12.size
    assert_equal "PR_kwDOWRKngM8AAAABYpI_yg", closing12.first["id"]
    assert_equal "OPEN", closing12.first["state"]
  end

  # INV-009: sanitization replaces only the owner segment of repository
  # locators — the repo-name segment of github.com/<o>/<r> must survive.
  def test_sanitized_fixture_keeps_repo_segment
    body = fixture("rest-issue-not-planned")["body"]
    assert_includes body, "https://github.com/external-owner/ruby/blob/v3_4_0/NEWS.md"
    refute_includes body, "external-owner/external-owner"
  end

  def collect_owners(node, owners)
    case node
    when Hash
      node.each do |key, value|
        if key == "nameWithOwner" && value.is_a?(String) && value.include?("/")
          owners << value.split("/", 2).first
        end
        collect_owners(value, owners)
      end
    when Array
      node.each { |value| collect_owners(value, owners) }
    when String
      # Keep these locator shapes in sync with external_owners_in /
      # sanitize_owners in experiments/github-api/sanitize.py.
      node.scan(%r{https?://api\.github\.com/repos/([A-Za-z0-9_.-]+)/}i) do |(owner)|
        owners << owner
      end
      node.scan(%r{https?://(?:www\.)?github\.com/([A-Za-z0-9_.-]+)/[A-Za-z0-9_.-]+}i) do |(owner)|
        owners << owner
      end
    end
  end
end
