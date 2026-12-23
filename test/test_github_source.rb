# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "digest"

class TestGitHubSource < Minitest::Test
  FIXTURES = File.expand_path("fixtures/github", __dir__)
  Source = Dan::Adapters::GitHub::Source
  Mapping = Dan::Adapters::GitHub::Mapping
  Http = Dan::Adapters::GitHub::Http
  API_BASE = "https://api.github.com"
  GRAPHQL_URL = "https://api.github.com/graphql"
  REPO_DAN_URL = "https://api.github.com/repos/ttbc-dev/dan"
  REPO_DAN_ID = "R_kgDOWRKngA"
  REPO_CLI_URL = "https://api.github.com/repos/cli/cli"
  REPO_CLI_ID = "R_cli_1"
  TOKEN = "test-explicit-token-abc123"
  CLOCK_TIME = Time.utc(2026, 12, 22, 12, 0, 0)

  class FakeTransport
    attr_reader :requests

    def initialize(routes)
      @routes = routes.map do |route|
        {
          "method" => route["method"], "url" => route["url"], "match" => route["match"],
          "responses" => route["responses"], "index" => 0
        }
      end
      @requests = []
    end

    def get(url:, headers:)
      perform("GET", url, headers, nil)
    end

    def post_json(url:, headers:, body:)
      perform("POST", url, headers, body)
    end

    def perform(method, url, headers, body)
      @requests << { "method" => method, "url" => url, "headers" => headers.dup, "body" => body }
      parsed = body ? JSON.parse(body) : nil
      route = @routes.find do |entry|
        entry["method"] == method && entry["url"] == url && route_match?(entry["match"], parsed)
      end
      return Mapping.failure("source_unavailable", "unexpected_request") if route.nil?

      index = [route["index"], route["responses"].length - 1].min
      spec = route["responses"][index]
      route["index"] += 1
      response_for(spec)
    end

    def count(method, url)
      @requests.count { |request| request["method"] == method && request["url"] == url }
    end

    private

    def route_match?(match, parsed)
      return true if match.nil?
      return false unless parsed.is_a?(Hash)

      if match["query_includes"]
        query = parsed["query"]
        return false unless query.is_a?(String) && query.include?(match["query_includes"])
      end
      if match["variables"]
        variables = parsed["variables"]
        return false unless variables.is_a?(Hash)

        match["variables"].each do |key, value|
          return false unless variables[key] == value
        end
      end
      true
    end

    def response_for(spec)
      return Mapping.failure("source_unavailable", spec["transport_error"]) if spec.key?("transport_error")
      if spec.key?("failure")
        return Mapping.failure(spec["failure"]["code"], spec["failure"]["detail"])
      end

      headers = {}
      (spec["headers"] || {}).each { |key, value| headers[key.downcase] = value }
      body = spec.key?("raw_body") ? spec["raw_body"] : JSON.generate(spec["body"])
      Mapping.success(Http::Response.new(status: spec["status"], headers: headers, body: body))
    end
  end

  # A caller-supplied transport need not lowercase response header
  # names — HTTP itself is case-insensitive, so an injected transport
  # may return the original capitalization.
  class VerbatimHeaderTransport < FakeTransport
    private

    def response_for(spec)
      return Mapping.failure("source_unavailable", spec["transport_error"]) if spec.key?("transport_error")
      return Mapping.failure(spec["failure"]["code"], spec["failure"]["detail"]) if spec.key?("failure")

      body = spec.key?("raw_body") ? spec["raw_body"] : JSON.generate(spec["body"])
      Mapping.success(Http::Response.new(status: spec["status"], headers: spec["headers"] || {}, body: body))
    end
  end

  class FakeClock
    attr_accessor :time

    def initialize(time)
      @time = time
    end

    def now
      @time
    end

    def advance(seconds)
      @time = @time + seconds
    end
  end

  class FakeSleeper
    attr_reader :waits

    def initialize(clock = nil)
      @clock = clock
      @waits = []
    end

    def wait(seconds)
      @waits << seconds
      @clock.advance(seconds) if @clock
    end
  end

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, "#{name}.json")))
  end

  def routes(name)
    fixture(name)["routes"]
  end

  def failure_cases
    fixture("source-failure-http")["cases"]
  end

  def native_policy
    Dan::Policy::DependencyPolicy.new(
      strategies: [Dan::Policy::DependencyStrategy.new(type: :github_native, section: nil, absent: nil)],
      completed_state_reasons: ["completed"]
    )
  end

  def markdown_policy(absent: :empty)
    Dan::Policy::DependencyPolicy.new(
      strategies: [Dan::Policy::DependencyStrategy.new(type: :markdown_section, section: "Dependencies", absent: absent)],
      completed_state_reasons: ["completed"]
    )
  end

  def build_source(route_list, repositories: ["ttbc-dev/dan"], dependency_policy: native_policy,
                   transport: nil, clock: nil, sleeper: nil, max_requests: 1000, max_retries: 0,
                   deadline_epoch: nil)
    @clock = clock || FakeClock.new(CLOCK_TIME)
    @sleeper = sleeper || FakeSleeper.new(@clock)
    @transport = transport || FakeTransport.new(route_list)
    Source.new(
      token: TOKEN, repositories: repositories, dependency_policy: dependency_policy,
      transport: @transport, clock: @clock, sleeper: @sleeper,
      max_requests: max_requests, max_retries: max_retries, deadline_epoch: deadline_epoch
    )
  end

  def ok_response(body, headers: nil)
    merged = { "content-type" => "application/json" }
    merged = merged.merge(headers) if headers
    { "status" => 200, "headers" => merged, "body" => body }
  end

  def meta_route(full_name, repo_id: REPO_DAN_ID, responses: nil)
    {
      "method" => "GET", "url" => "#{API_BASE}/repos/#{full_name}",
      "responses" => responses || [ok_response({ "node_id" => repo_id, "full_name" => full_name })]
    }
  end

  def list_route(full_name, body, headers: nil, responses: nil)
    {
      "method" => "GET", "url" => "#{API_BASE}/repos/#{full_name}/issues?state=all&per_page=100",
      "responses" => responses || [ok_response(body, headers: headers)]
    }
  end

  def deps_routes(full_name, number, blocked: [], blocking: [])
    base = "#{API_BASE}/repos/#{full_name}/issues/#{number}/dependencies"
    [
      { "method" => "GET", "url" => "#{base}/blocked_by?per_page=100", "responses" => [ok_response(blocked)] },
      { "method" => "GET", "url" => "#{base}/blocking?per_page=100", "responses" => [ok_response(blocking)] }
    ]
  end

  def graphql_body(repo_id, issue_id, number, updated_at, conn_key, nodes, page_info)
    {
      "data" => {
        "repository" => {
          "id" => repo_id,
          "issue" => {
            "id" => issue_id, "number" => number, "updatedAt" => updated_at,
            conn_key => { "pageInfo" => page_info, "nodes" => nodes }
          }
        }
      }
    }
  end

  def assoc_routes(issue_id:, number:, updated_at:, repo_id: REPO_DAN_ID,
                   closing_nodes: [], timeline_nodes: [], closing_pages: nil)
    closing_routes =
      if closing_pages
        closing_pages.map do |page|
          match = { "query_includes" => "closedByPullRequestsReferences",
                    "variables" => { "number" => number, "after" => page[:after] } }
          {
            "method" => "POST", "url" => GRAPHQL_URL, "match" => match,
            "responses" => [ok_response(graphql_body(repo_id, issue_id, number, updated_at,
                                                     "closedByPullRequestsReferences", page[:nodes], page[:page_info]))]
          }
        end
      else
        [{
          "method" => "POST", "url" => GRAPHQL_URL,
          "match" => { "query_includes" => "closedByPullRequestsReferences",
                       "variables" => { "number" => number } },
          "responses" => [ok_response(graphql_body(repo_id, issue_id, number, updated_at,
                                                   "closedByPullRequestsReferences", closing_nodes,
                                                   { "hasNextPage" => false, "endCursor" => nil }))]
        }]
      end
    timeline_routes = [{
      "method" => "POST", "url" => GRAPHQL_URL,
      "match" => { "query_includes" => "timelineItems", "variables" => { "number" => number } },
      "responses" => [ok_response(graphql_body(repo_id, issue_id, number, updated_at,
                                               "timelineItems", timeline_nodes,
                                               { "hasNextPage" => false, "endCursor" => nil }))]
    }]
    closing_routes + timeline_routes
  end

  def synthetic_issue(node_id:, number:, updated_at: "2026-12-18T15:27:09Z",
                      body: "## Goal\n\nx\n",
                      repository_url: REPO_DAN_URL, extra: {})
    {
      "node_id" => node_id, "number" => number, "title" => "Synthetic issue #{number}",
      "body" => body, "labels" => [], "milestone" => nil, "state" => "open",
      "state_reason" => nil, "created_at" => updated_at, "updated_at" => updated_at,
      "repository_url" => repository_url
    }.merge(extra)
  end

  def replace_route(route_list, url_fragment, responses)
    route_list.map do |route|
      route["url"].include?(url_fragment) ? route.merge("responses" => responses) : route
    end
  end

  def full_issue_routes(payload, repo_id: REPO_DAN_ID, full_name: "ttbc-dev/dan")
    number = payload["number"]
    meta_route(full_name, repo_id: repo_id) +
      list_route(full_name, [payload]) +
      deps_routes(full_name, number) +
      assoc_routes(issue_id: payload["node_id"], number: number,
                   updated_at: payload["updated_at"], repo_id: repo_id)
  end

  # INV-012 / INV-001 / INV-003: scope, token and policy validation happens
  # before any IO; invalid inputs raise ArgumentError.
  def test_scope_token_and_policy_validation_fails_before_io
    transport = FakeTransport.new([])
    clock = FakeClock.new(CLOCK_TIME)
    base = {
      token: TOKEN, repositories: ["ttbc-dev/dan"], dependency_policy: native_policy,
      transport: transport, clock: clock, sleeper: FakeSleeper.new(clock)
    }

    bad_repositories = [
      [], Array.new(65) { |i| "ttbc-dev/repo#{i}" },
      ["ttbc-dev/dan", "TTBC-DEV/DAN"], ["not-a-repo"], ["owner/repo/extra"],
      ["/repo"], ["owner/"], ["."], ["owner/.."], [123], ["owner/repo\nx"], ["owner/repo?"],
      # INV-003 (shadow f8a933eb): a foreign encoding tag or invalid UTF-8
      # bytes raise the documented ArgumentError, never
      # Encoding::CompatibilityError.
      ["ttbc-dev/dan".encode(Encoding::UTF_16LE)],
      [("ttbc-dev/dan" + 0xFF.chr).b]
    ]
    bad_repositories.each do |repos|
      assert_raises(ArgumentError, repos.inspect) { Source.new(**base.merge(repositories: repos)) }
    end

    [nil, "", "   ", "tok\nen", "a b", "x" * 4097, 123].each do |token|
      assert_raises(ArgumentError, token.inspect) { Source.new(**base.merge(token: token)) }
    end

    # INV-006 (pi FIND-002): a binary-tagged token with non-ASCII bytes
    # raises the constructor's ArgumentError instead of
    # Encoding::CompatibilityError.
    binary_token = ("t" + 0xFF.chr).b
    assert_raises(ArgumentError) { Source.new(**base.merge(token: binary_token)) }
    assert_raises(ArgumentError) { Source.new(**base.merge(token: ("Bearer t" + 0xC3.chr).b)) }

    # INV-002 (shadow fec5df18): a token carrying a non-ASCII-compatible
    # tag whose bytes are valid UTF-8 is normalized at construction — the
    # stored credential and the Authorization header built from it are
    # UTF-8. Before the fix, "copy << token" raised
    # Encoding::CompatibilityError on the non-ASCII-bytes case.
    ["toké-x", TOKEN].each do |content|
      tagged = content.dup.force_encoding(Encoding::UTF_16LE)
      normalized_transport = FakeTransport.new(routes("source-transcript-happy"))
      normalized = Source.new(
        token: tagged, repositories: ["ttbc-dev/dan"], dependency_policy: native_policy,
        transport: normalized_transport, clock: clock, sleeper: FakeSleeper.new(clock)
      )
      assert normalized.observe.ok?, content.inspect
      auth = normalized_transport.requests.map { |r| r["headers"]["Authorization"] }.uniq
      assert_equal ["Bearer #{content}"], auth
      assert_equal Encoding::UTF_8, auth.first.encoding
    end

    [nil, "policy", Object.new].each do |policy|
      assert_raises(ArgumentError) { Source.new(**base.merge(dependency_policy: policy)) }
    end

    # INV-002 (shadow bc3f8af7): a DependencyPolicy instance with a
    # malformed strategies member would pass the bare class check and
    # raise NoMethodError inside observe — after network IO — so it must
    # fail at construction like every other caller-contract violation.
    [
      Dan::Policy::DependencyPolicy.new(strategies: nil, completed_state_reasons: ["completed"]),
      Dan::Policy::DependencyPolicy.new(strategies: [Object.new], completed_state_reasons: ["completed"]),
      Dan::Policy::DependencyPolicy.new(strategies: ["github_native"], completed_state_reasons: ["completed"])
    ].each do |policy|
      assert_raises(ArgumentError) { Source.new(**base.merge(dependency_policy: policy)) }
    end

    # INV-004 (shadow 2637ef4f): instance-shaped strategies whose fields
    # violate the dan.config/v1 dependencyStrategy contract fail at
    # construction too — a bad type would extract nothing silently, and
    # a bad markdown_section would only fail after network IO.
    strategy = Dan::Policy::DependencyStrategy
    [
      strategy.new(type: nil, section: nil, absent: nil),
      strategy.new(type: :bogus, section: nil, absent: nil),
      strategy.new(type: :github_native, section: "x", absent: nil),
      strategy.new(type: :github_native, section: nil, absent: :empty),
      strategy.new(type: :markdown_section, section: nil, absent: :empty),
      strategy.new(type: :markdown_section, section: "x" * 1025, absent: :empty),
      strategy.new(type: :markdown_section, section: "Dependencies", absent: nil),
      strategy.new(type: :markdown_section, section: "Dependencies", absent: :bogus),
      strategy.new(type: :markdown_section, section: "Dependencies", absent: "empty")
    ].each do |malformed|
      policy = Dan::Policy::DependencyPolicy.new(
        strategies: [malformed], completed_state_reasons: ["completed"]
      )
      assert_raises(ArgumentError) { Source.new(**base.merge(dependency_policy: policy)) }
    end

    [0, -1, 100_001, "10"].each do |count|
      assert_raises(ArgumentError) { Source.new(**base.merge(max_requests: count)) }
    end
    [-1, 6, "1"].each do |retries|
      assert_raises(ArgumentError) { Source.new(**base.merge(max_retries: retries)) }
    end
    [Float::INFINITY, Float::NAN, "1", Complex(1, 1), Complex(1, 0)].each do |deadline|
      assert_raises(ArgumentError) { Source.new(**base.merge(deadline_epoch: deadline)) }
    end

    # INV-002 (shadow 088747ff): a finite non-real Numeric (Complex) is a
    # programming error caught at construction, never an ArgumentError
    # escaping observe at the deadline comparison.
    assert_empty transport.requests
  end

  # INV-004 (shadow 65f143aa): construction validates a UTF-8 view of
  # the markdown section — it must also store that normalized frozen
  # view, not the caller's foreign-tagged (or mutable) string, or the
  # failure moves into extraction after network IO.
  def test_policy_stores_normalized_frozen_utf8_strategies
    strategy = Dan::Policy::DependencyStrategy
    section = "Dependencies".dup.force_encoding(Encoding::UTF_16LE)
    policy = Dan::Policy::DependencyPolicy.new(
      strategies: [strategy.new(type: :markdown_section, section: section, absent: :empty)],
      completed_state_reasons: ["completed"]
    )
    issue16 = synthetic_issue(node_id: "I_src16", number: 16, body: "## Dependencies\n\n- [ ] #12\n")
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [issue16]),
      { "method" => "GET", "url" => "#{REPO_DAN_URL}/issues/12",
        "responses" => [ok_response(synthetic_issue(node_id: "I_src12", number: 12))] },
      *assoc_routes(issue_id: "I_src16", number: 16, updated_at: issue16["updated_at"]),
      *assoc_routes(issue_id: "I_src12", number: 12, updated_at: "2026-12-18T15:27:09Z")
    ]
    source = build_source(route_list, dependency_policy: policy)
    stored = source.instance_variable_get(:@dependency_policy).strategies.first
    assert_equal Encoding::UTF_8, stored.section.encoding
    assert_equal "Dependencies", stored.section
    assert_predicate stored.section, :frozen?

    # The normalized policy still drives extraction end-to-end.
    result = source.observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"

    # The caller's mutable section cannot change what observe consumes —
    # the observation must still extract the Dependencies edge (16 -> 12),
    # not silently extract nothing under the mutated section name
    # (pi FIND-001, round 12).
    mutable = +"Dependencies"
    mutable_policy = Dan::Policy::DependencyPolicy.new(
      strategies: [strategy.new(type: :markdown_section, section: mutable, absent: :empty)],
      completed_state_reasons: ["completed"]
    )
    mutable_source = build_source(route_list, dependency_policy: mutable_policy)
    mutable.replace("Other")
    result = mutable_source.observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value
    source_issue = snapshot.issues.find { |issue| issue.display_number == 16 }
    target_issue = snapshot.issues.find { |issue| issue.display_number == 12 }
    refute_nil source_issue
    refute_nil target_issue
    edge = snapshot.dependencies.find do |dependency|
      dependency.source == source_issue.identity && dependency.target == target_issue.identity
    end
    refute_nil edge, "post-construction mutation must not change what observe consumes"
  end

  # INV-014 / INV-015 / INV-003: a recorded happy transcript emits a
  # schema-valid complete snapshot with canonical facts, digest and
  # in-flight associations; PR payloads in the issue list are skipped.
  def test_happy_path_emits_schema_valid_complete_snapshot
    source = build_source(routes("source-transcript-happy"))
    result = source.observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value

    assert_instance_of Dan::Domain::Snapshot, snapshot
    assert_equal "2026-12-22T12:00:00Z", snapshot.observed_at
    assert_equal "github", snapshot.source.adapter
    assert_equal "1", snapshot.source.version
    assert_equal [Dan::Domain::RepositoryRef.new(host: "github.com", repository: REPO_DAN_ID)],
                 snapshot.scope
    assert snapshot.complete
    assert_equal :complete, snapshot.coverage.issues
    assert_equal :complete, snapshot.coverage.dependencies
    assert_equal :complete, snapshot.coverage.in_flight
    assert_empty Dan::Schema.check_ref("dan.snapshot/v1", snapshot.to_h)

    assert_equal [12, 13], snapshot.issues.map(&:display_number)
    issue12 = snapshot.issues.find { |issue| issue.display_number == 12 }
    issue13 = snapshot.issues.find { |issue| issue.display_number == 13 }

    rest12 = fixture("rest-issue-12")
    rest13 = fixture("rest-issue")
    assert_equal rest12["updated_at"], issue12.revision
    assert_equal Digest::SHA256.hexdigest("s1-issue-v1:" + rest12["title"] + "\n" + rest12["body"]),
                 issue12.content_digest
    assert_equal rest13["updated_at"], issue13.revision
    assert_equal Digest::SHA256.hexdigest("s1-issue-v1:" + rest13["title"] + "\n" + rest13["body"]),
                 issue13.content_digest
    assert_predicate issue12, :proposal_bound?
    assert_predicate issue13, :proposal_bound?
    assert_empty issue13.in_flight
    assert_equal 1, issue12.in_flight.length
    fact = issue12.in_flight.first
    assert_equal "pull_request", fact.kind
    assert_equal "PR_kwDOWRKngM8AAAABYpI_yg", fact.ref
    assert_equal "open", fact.state
    assert_empty snapshot.dependencies

    # PR #35 in the issue list was skipped, not emitted as an issue.
    refute_includes snapshot.issues.map(&:display_number), 35

    # Explicit credential is sent only as the Authorization header.
    refute_empty @transport.requests
    @transport.requests.each do |request|
      assert_equal "Bearer #{TOKEN}", request["headers"]["Authorization"]
    end
  end

  # INV-004: a 401 fails the entire observation as authentication_failed,
  # both at repository resolution and mid-observation.
  def test_authentication_failure_fails_whole_observation
    unauthorized = failure_cases["401"]
    at_meta = build_source([meta_route("ttbc-dev/dan", responses: [unauthorized])])
    result = at_meta.observe
    refute result.ok?
    assert_nil result.value
    assert_equal "authentication_failed", result.failure_code
    assert_equal "authentication_failed", result.detail

    mid = replace_route(
      routes("source-transcript-happy"),
      "/issues/13/dependencies/blocked_by", [unauthorized]
    )
    mid_result = build_source(mid).observe
    refute mid_result.ok?
    assert_nil mid_result.value
    assert_equal "authentication_failed", mid_result.failure_code
  end

  # INV-005: recorded HTTP failures, malformed payloads and partial
  # pagination fail the entire observation as source_unavailable; no
  # partial snapshot is emitted.
  def test_required_read_failures_fail_closed_as_source_unavailable
    cases = failure_cases
    expectations = {
      "403_forbidden" => ["source_unavailable", "forbidden"],
      "404" => ["source_unavailable", "not_found"],
      "410" => ["source_unavailable", "gone"],
      "301" => ["source_unavailable", "redirect_not_followed"],
      "422" => ["invalid_request", "validation_error"],
      "500" => ["source_unavailable", "server_error"],
      "503" => ["source_unavailable", "server_error"],
      "transport_error" => ["source_unavailable", "transport_error"],
      "tls_error" => ["source_unavailable", "tls_error"],
      "response_too_large" => ["source_unavailable", "response_too_large"],
      "malformed_json" => ["source_unavailable", "malformed_json"]
    }
    expectations.each do |name, (code, detail)|
      route_list = [meta_route("ttbc-dev/dan", responses: [cases[name]])]
      result = build_source(route_list).observe
      refute result.ok?, "#{name} unexpectedly succeeded"
      assert_nil result.value, name
      assert_equal code, result.failure_code, name
      assert_equal detail, result.detail, name
    end

    # Recorded partial pagination: page 2 returns 500 after page 1 succeeded.
    partial = build_source(routes("source-partial-pagination")).observe
    refute partial.ok?
    assert_nil partial.value
    assert_equal "source_unavailable", partial.failure_code
    assert_equal "server_error", partial.detail

    # Malformed Link header / untrusted next host / ambiguous next links.
    link_cases = {
      "garbage" => "malformed_link",
      "<https://api.github.com/x>; rel=" => "malformed_link",
      "<https://evil.example/x>; rel=\"next\"" => "untrusted_next_link",
      "<https://api.github.com/a>; rel=\"next\", <https://api.github.com/b>; rel=\"next\"" => "malformed_link",
      # A present-but-empty header is malformed evidence, not a final page.
      "" => "malformed_link",
      "   " => "malformed_link",
      # Control bytes inside a rel token or a part URL are malformed, not
      # silently "not next" / ignored.
      "<https://api.github.com/x>; rel=\"nex\u0001t\"" => "malformed_link",
      "<https://api.github.com/a\u0001>; rel=\"last\"" => "malformed_link",
      "<https://api.github.com/a\x01>; rel=\"next\"" => "malformed_link",
      # A control byte that is not legal OWS (only SP/HTAB are, per RFC
      # 7230) is malformed even where the part grammar's \s* would absorb
      # it — a stray VT between the URL and the parameter, for example.
      "<https://api.github.com/x>\x0b; rel=\"next\"" => "malformed_link",
      "<https://api.github.com/x>\x0b; rel=\"next\",<https://api.github.com/y>; rel=\"last\"" => "malformed_link",
      # RFC 8288 defines rel as one or more relation types: an empty or
      # whitespace-only value is malformed, not "a different rel".
      "<https://api.github.com/x>; rel=\"\"" => "malformed_link",
      "<https://api.github.com/x>; rel=\"   \"" => "malformed_link",
      # A non-ASCII byte or a token outside the relation-type grammar
      # (reg-name or absolute URI) is malformed too — otherwise
      # "next\xC2\xA0" would end pagination without following the real
      # next page.
      "<https://api.github.com/x>; rel=\"next\xC2\xA0\"" => "malformed_link",
      "<https://api.github.com/x>; rel=\"!!!\"" => "malformed_link",
      # A link-value requires a rel parameter, and every link-param must
      # satisfy `name = value`: a missing rel or a bare/junk parameter
      # is malformed evidence, not a valid last page.
      "<https://api.github.com/x>; title=\"x\"" => "malformed_link",
      "<https://api.github.com/x>; foo" => "malformed_link",
      "<https://api.github.com/x>; rel=\"next\" garbage" => "malformed_link"
    }
    link_cases.each do |header, detail|
      route_list = replace_route(
        routes("source-transcript-happy"),
        "/issues?state=all", [ok_response([fixture("rest-issue")], headers: { "link" => header })]
      )
      result = build_source(route_list).observe
      refute result.ok?, header
      assert_equal "source_unavailable", result.failure_code, header
      assert_equal detail, result.detail, header
      refute_includes @transport.requests.map { |request| request["url"] }, "https://evil.example/x"
    end

    # Malformed repository payload / identity / list / issue shapes.
    malformed_repo = build_source([meta_route("ttbc-dev/dan", responses: [ok_response([])])]).observe
    assert_equal "malformed_repository_payload", malformed_repo.detail
    missing_id = build_source(
      [meta_route("ttbc-dev/dan", responses: [ok_response({ "full_name" => "ttbc-dev/dan" })])]
    ).observe
    assert_equal "repository_identity_invalid", missing_id.detail
    wrong_name = build_source(
      [meta_route("ttbc-dev/dan",
                  responses: [ok_response({ "node_id" => REPO_DAN_ID, "full_name" => "ttbc-dev/other" })])]
    ).observe
    assert_equal "repository_identity_invalid", wrong_name.detail

    malformed_list = build_source(
      [meta_route("ttbc-dev/dan"), list_route("ttbc-dev/dan", { "not" => "array" })]
    ).observe
    assert_equal "malformed_issue_list", malformed_list.detail
    malformed_entry = build_source(
      [meta_route("ttbc-dev/dan"), list_route("ttbc-dev/dan", ["not-an-object"])]
    ).observe
    assert_equal "malformed_issue", malformed_entry.detail

    # GraphQL malformed pageInfo / missing nodes / error body.
    bad_page_info = replace_route(
      routes("source-transcript-happy"),
      "graphql",
      [ok_response(graphql_body(REPO_DAN_ID, fixture("rest-issue-12")["node_id"], 12,
                                fixture("rest-issue-12")["updated_at"],
                                "closedByPullRequestsReferences", [],
                                { "hasNextPage" => "yes", "endCursor" => nil }))]
    )
    page_info_result = build_source(bad_page_info).observe
    assert_equal "malformed_page_info", page_info_result.detail

    missing_cursor = replace_route(
      routes("source-transcript-happy"),
      "graphql",
      [ok_response(graphql_body(REPO_DAN_ID, fixture("rest-issue-12")["node_id"], 12,
                                fixture("rest-issue-12")["updated_at"],
                                "closedByPullRequestsReferences", [],
                                { "hasNextPage" => true, "endCursor" => nil }))]
    )
    cursor_result = build_source(missing_cursor).observe
    assert_equal "malformed_page_info", cursor_result.detail

    graphql_errors = replace_route(
      routes("source-transcript-happy"),
      "graphql",
      [ok_response({ "errors" => [{ "type" => "NOT_FOUND" }] })]
    )
    errors_result = build_source(graphql_errors).observe
    assert_equal "source_unavailable", errors_result.failure_code
    assert_equal "graphql_error", errors_result.detail
  end

  # INV-006: retries are bounded, honor Retry-After/rate-limit reset/backoff
  # waits only within the deadline, and count against the budget.
  def test_retries_are_bounded_and_respect_retry_after
    cases = failure_cases
    list_ok = ok_response([fixture("rest-issue")])

    # 429 Retry-After 3 then success.
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all",
                               [cases["429"], list_ok])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 2).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal [3.0], sleeper.waits
    assert_equal 2, @transport.count("GET", "#{REPO_DAN_URL}/issues?state=all&per_page=100")
    assert_equal CLOCK_TIME + 3, clock.now

    # 403 with rate-limit headers (Retry-After 2) then success.
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all",
                               [cases["403_rate_limited"], list_ok])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 2).observe
    assert result.ok?
    assert_equal [2.0], sleeper.waits

    # 403 with X-RateLimit-Remaining 0 and reset in the future.
    reset = (CLOCK_TIME.to_i + 4).to_s
    rate_limit = {
      "status" => 403, "headers" => { "x-ratelimit-remaining" => "0", "x-ratelimit-reset" => reset },
      "body" => { "message" => "API rate limit exceeded" }
    }
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all",
                               [rate_limit, list_ok])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 2).observe
    assert result.ok?
    assert_equal [4.0], sleeper.waits

    # Plain 403 is not a rate limit: no retry.
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all",
                               [cases["403_forbidden"]])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 2).observe
    assert_equal "source_unavailable", result.failure_code
    assert_equal "forbidden", result.detail
    assert_empty sleeper.waits
    assert_equal 1, @transport.count("GET", "#{REPO_DAN_URL}/issues?state=all&per_page=100")

    # Persistent 429: bounded attempts, no unbounded loop.
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all", [cases["429"]])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 2).observe
    assert_equal "source_unavailable", result.failure_code
    assert_equal "rate_limited", result.detail
    assert_equal [3.0, 3.0], sleeper.waits
    assert_equal 3, @transport.count("GET", "#{REPO_DAN_URL}/issues?state=all&per_page=100")

    # 500 then success with exponential backoff; persistent 500 bounded.
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all",
                               [cases["500"], list_ok])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 1).observe
    assert result.ok?
    assert_equal [0.5], sleeper.waits

    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all", [cases["500"]])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 2).observe
    assert_equal "server_error", result.detail
    assert_equal [0.5, 1.0], sleeper.waits
    assert_equal 3, @transport.count("GET", "#{REPO_DAN_URL}/issues?state=all&per_page=100")

    # Transport error retries, then succeeds.
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all",
                               [cases["transport_error"], list_ok])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 1).observe
    assert result.ok?
    assert_equal [0.5], sleeper.waits

    # Retry-After above the wait cap fails immediately without sleeping.
    long_wait = { "status" => 429, "headers" => { "retry-after" => "61" }, "body" => {} }
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all", [long_wait])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 2).observe
    assert_equal "rate_limited", result.detail
    assert_empty sleeper.waits

    # A wait that does not fit the deadline fails without sleeping.
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all", [cases["429"]])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(
      route_list, clock: clock, sleeper: sleeper, max_retries: 2,
      deadline_epoch: CLOCK_TIME.to_f + 2
    ).observe
    assert_equal "deadline_exceeded", result.detail
    assert_empty sleeper.waits
  end

  # INV-007: request budget and deadline bound every required read,
  # including retries; exhaustion fails closed instead of truncating.
  def test_request_budget_and_deadline_fail_closed
    # Happy observation needs 10 requests (1 meta + 1 list + 4 deps + 4 graphql).
    budget = build_source(routes("source-transcript-happy"), max_requests: 2).observe
    refute budget.ok?
    assert_nil budget.value
    assert_equal "source_unavailable", budget.failure_code
    assert_equal "budget_exhausted", budget.detail
    assert_equal 2, @transport.requests.length

    # Retries consume the same request budget.
    cases = failure_cases
    list_ok = ok_response([fixture("rest-issue")])
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all",
                               [cases["429"], list_ok])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    retried = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 2,
                           max_requests: 2).observe
    assert_equal "budget_exhausted", retried.detail
    assert_equal 2, @transport.requests.length

    # A deadline already passed fails before any request.
    expired = build_source(
      routes("source-transcript-happy"), deadline_epoch: CLOCK_TIME.to_f - 1
    ).observe
    refute expired.ok?
    assert_nil expired.value
    assert_equal "source_unavailable", expired.failure_code
    assert_equal "deadline_exceeded", expired.detail
    assert_empty @transport.requests
  end

  # INV-008: REST pagination follows Link rel=next verbatim, treats a page
  # without next as final, and fails closed on untrusted links.
  def test_rest_pagination_follows_link_next_verbatim
    page2 = "https://api.github.com/repositories/1494394752/issues?state=all&per_page=100&after=CURSOR1"
    result = build_source(routes("source-pagination-rest")).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value
    assert_equal [12, 13], snapshot.issues.map(&:display_number).sort
    assert snapshot.complete
    assert_equal 1, @transport.count("GET", page2)
    urls = @transport.requests.map { |request| request["url"] }
    refute(urls.any? { |url| url.include?("page=2") }, "must not construct page numbers")
    assert_equal page2, urls[2]

    # A rel="last" link without rel="next" is the final page.
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "link" => "<https://api.github.com/repositories/1494394752/issues?state=all&per_page=100&page=2>; rel=\"last\""
      })]
    )
    final = build_source(route_list).observe
    assert final.ok?, "#{final.failure_code} #{final.detail}"
    assert_equal 1, final.value.issues.length
    assert_equal 1, @transport.count("GET", "#{REPO_DAN_URL}/issues?state=all&per_page=100")
  end

  # INV-009: GraphQL pagination follows after: endCursor until hasNextPage
  # is false; duplicates across pages collapse.
  def test_graphql_pagination_follows_end_cursor
    result = build_source(routes("source-pagination-graphql")).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    issue = result.value.issues.first
    assert_equal 12, issue.display_number
    by_ref = issue.in_flight.to_h { |fact| [fact.ref, fact.state] }
    assert_equal({ "PR_pageA" => "open", "PR_pageB" => "merged" }, by_ref)
    assert_equal issue.in_flight.sort_by { |fact| [fact.ref, fact.state] }, issue.in_flight

    closing_requests = @transport.requests.select do |request|
      request["body"] && request["body"].include?("closedByPullRequestsReferences")
    end
    assert_equal 2, closing_requests.length
    afters = closing_requests.map { |request| JSON.parse(request["body"])["variables"]["after"] }
    assert_equal [nil, "CUR1"], afters
  end

  # INV-010: issue-list PR payloads are skipped; an explicit issue read
  # returning a PR payload fails closed as invalid_request/not_an_issue.
  def test_issue_list_skips_prs_but_explicit_issue_read_rejects_pr
    happy = build_source(routes("source-transcript-happy")).observe
    assert happy.ok?
    assert_equal [12, 13], happy.value.issues.map(&:display_number).sort

    pr_payload = fixture("rest-pr-payload").merge("number" => 12)
    routes_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [synthetic_issue(
        node_id: "I_src16", number: 16,
        body: "## Dependencies\n\n- [ ] #12\n"
      )]),
      { "method" => "GET", "url" => "#{REPO_DAN_URL}/issues/12", "responses" => [ok_response(pr_payload)] },
      *assoc_routes(issue_id: "I_src16", number: 16, updated_at: "2026-12-18T15:27:09Z")
    ]
    result = build_source(routes_list, dependency_policy: markdown_policy).observe
    refute result.ok?
    assert_nil result.value
    assert_equal "invalid_request", result.failure_code
    assert_equal "not_an_issue", result.detail
  end

  # INV-011 / INV-001: in-scope dependency targets outside the initial list
  # are fetched as secondary reads until fixpoint; out-of-scope targets are
  # never fetched and stay unresolved edges without widening scope.
  def test_secondary_target_reads_stay_within_authorized_scope
    result = build_source(routes("source-secondary-read"), dependency_policy: markdown_policy).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value

    assert_equal [12, 16], snapshot.issues.map(&:display_number).sort
    assert_equal 1, @transport.count("GET", "#{REPO_DAN_URL}/issues/12")
    assert_equal 0, @transport.count("GET", "#{REPO_DAN_URL}/issues/16")
    urls = @transport.requests.map { |request| request["url"] }
    refute(urls.any? { |url| url.include?("cli/cli") }, "out-of-scope repo must never be requested")
    assert urls.all? { |url| url.start_with?(API_BASE + "/") }
    assert_equal [REPO_DAN_ID], snapshot.scope.map(&:repository)
    assert snapshot.complete

    issue16 = snapshot.issues.find { |issue| issue.display_number == 16 }
    issue12 = snapshot.issues.find { |issue| issue.display_number == 12 }
    resolved = snapshot.dependencies.find { |edge| edge.source == issue16.identity && edge.target == issue12.identity }
    refute_nil resolved
    assert_equal "markdown_section:Dependencies", resolved.origin
    foreign = snapshot.dependencies.find { |edge| edge.target_ref == "cli/cli#15366" }
    refute_nil foreign
    assert_nil foreign.target
    assert_equal issue16.identity, foreign.source

    # A target already observed in the list is not re-fetched.
    sec16 = synthetic_issue(node_id: "I_src16", number: 16,
                            body: "## Dependencies\n\n- [ ] #12\n")
    sec12 = synthetic_issue(node_id: "I_src12", number: 12, body: "## Goal\n\nx\n")
    routes_observed = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [sec16, sec12]),
      *assoc_routes(issue_id: sec16["node_id"], number: 16, updated_at: sec16["updated_at"]),
      *assoc_routes(issue_id: sec12["node_id"], number: 12, updated_at: sec12["updated_at"])
    ]
    observed_result = build_source(routes_observed, dependency_policy: markdown_policy).observe
    assert observed_result.ok?, "#{observed_result.failure_code} #{observed_result.detail}"
    assert_equal 0, @transport.count("GET", "#{REPO_DAN_URL}/issues/12")

    # A cross-repository target inside the authorized scope IS fetched;
    # scope contains both authorized repositories.
    cli15366 = synthetic_issue(
      node_id: "I_cli15366", number: 15366, repository_url: REPO_CLI_URL,
      body: "## Goal\n\nforeign repo but authorized\n"
    )
    routes_multi = [
      meta_route("ttbc-dev/dan", repo_id: REPO_DAN_ID),
      meta_route("cli/cli", repo_id: REPO_CLI_ID),
      list_route("ttbc-dev/dan", [synthetic_issue(
        node_id: "I_src16", number: 16,
        body: "## Dependencies\n\n- [ ] cli/cli#15366\n"
      )]),
      list_route("cli/cli", []),
      { "method" => "GET", "url" => "#{REPO_CLI_URL}/issues/15366",
        "responses" => [ok_response(cli15366)] },
      *assoc_routes(issue_id: sec16["node_id"], number: 16, updated_at: sec16["updated_at"]),
      *assoc_routes(issue_id: cli15366["node_id"], number: 15366, updated_at: cli15366["updated_at"],
                    repo_id: REPO_CLI_ID)
    ]
    multi = build_source(
      routes_multi, repositories: ["ttbc-dev/dan", "cli/cli"], dependency_policy: markdown_policy
    ).observe
    assert multi.ok?, "#{multi.failure_code} #{multi.detail}"
    assert_equal [REPO_CLI_ID, REPO_DAN_ID].sort, multi.value.scope.map(&:repository).sort
    assert_equal 1, @transport.count("GET", "#{REPO_CLI_URL}/issues/15366")
    issue16_multi = multi.value.issues.find { |issue| issue.display_number == 16 }
    target_edge = multi.value.dependencies.find do |edge|
      edge.source == issue16_multi.identity && edge.target && edge.target.repository.repository == REPO_CLI_ID
    end
    refute_nil target_edge
    assert_equal "I_cli15366", target_edge.target.issue
  end

  # INV-003 (shadow 2fcd9257): a reverse-blocking source's repository is an
  # owner/name designator (the shadow-scope value native_blocking_refs was
  # given), not an opaque node_id. An opaque node_id that textually equals
  # an authorized designator must not misroute the secondary fetch.
  def test_secondary_target_resolves_blocking_source_by_designator
    acme_url = "https://api.github.com/repos/acme/thing"
    dan_issue = synthetic_issue(node_id: "I_13", number: 13)
    acme_issue = synthetic_issue(node_id: "I_21", number: 21, repository_url: acme_url)
    blocking_item = { "node_id" => "I_16", "number" => 16, "repository_url" => REPO_DAN_URL }
    fetched16 = synthetic_issue(node_id: "I_16", number: 16)

    route_list = [
      meta_route("ttbc-dev/dan"),
      # acme/thing's opaque node_id collides textually with dan's designator.
      meta_route("acme/thing", repo_id: "ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [dan_issue]),
      list_route("acme/thing", [acme_issue]),
      *assoc_routes(issue_id: "I_13", number: 13, updated_at: dan_issue["updated_at"]),
      *deps_routes("ttbc-dev/dan", 13),
      *assoc_routes(issue_id: "I_21", number: 21, updated_at: acme_issue["updated_at"],
                    repo_id: "ttbc-dev/dan"),
      { "method" => "GET", "url" => "#{acme_url}/issues/21/dependencies/blocked_by?per_page=100",
        "responses" => [ok_response([])] },
      { "method" => "GET", "url" => "#{acme_url}/issues/21/dependencies/blocking?per_page=100",
        "responses" => [ok_response([blocking_item])] },
      { "method" => "GET", "url" => "#{REPO_DAN_URL}/issues/16",
        "responses" => [ok_response(fetched16)] },
      *assoc_routes(issue_id: "I_16", number: 16, updated_at: fetched16["updated_at"]),
      *deps_routes("ttbc-dev/dan", 16)
    ]
    result = build_source(route_list, repositories: ["ttbc-dev/dan", "acme/thing"]).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal 1, @transport.count("GET", "#{REPO_DAN_URL}/issues/16")
    assert_equal 0, @transport.count("GET", "#{acme_url}/issues/16")
  end

  # INV-003 (shadow bc3f8af7): a secondary read must bind to the exact
  # node_id the blocking observation carried — the same repository+number
  # under a different opaque id is a different issue entirely.
  def test_secondary_fetch_rejects_node_id_mismatch
    dan_issue = synthetic_issue(node_id: "I_13", number: 13)
    blocking_item = { "node_id" => "I_blocker", "number" => 17, "repository_url" => REPO_DAN_URL }
    fetched17 = synthetic_issue(node_id: "I_different", number: 17)

    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [dan_issue]),
      *deps_routes("ttbc-dev/dan", 13, blocking: [blocking_item]),
      *assoc_routes(issue_id: "I_13", number: 13, updated_at: dan_issue["updated_at"]),
      { "method" => "GET", "url" => "#{REPO_DAN_URL}/issues/17",
        "responses" => [ok_response(fetched17)] }
    ]
    result = build_source(route_list, dependency_policy: native_policy).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "issue_identity_mismatch", result.detail
  end

  # INV-003 (shadow bc3f8af7): when the designator+number is already
  # observed under a different node_id than the blocking list reported,
  # that is upstream identity confusion — not a resolvable target.
  def test_secondary_observed_node_id_mismatch_fails_closed
    issue13 = synthetic_issue(node_id: "I_13", number: 13)
    issue16 = synthetic_issue(node_id: "I_16", number: 16)
    blocking_item = { "node_id" => "I_other", "number" => 16, "repository_url" => REPO_DAN_URL }

    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [issue13, issue16]),
      *deps_routes("ttbc-dev/dan", 13, blocking: [blocking_item]),
      *deps_routes("ttbc-dev/dan", 16),
      *assoc_routes(issue_id: "I_13", number: 13, updated_at: issue13["updated_at"]),
      *assoc_routes(issue_id: "I_16", number: 16, updated_at: issue16["updated_at"])
    ]
    result = build_source(route_list, dependency_policy: native_policy).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "issue_identity_mismatch", result.detail
    assert_equal 0, @transport.count("GET", "#{REPO_DAN_URL}/issues/16")
  end

  # INV-003 (shadow bc3f8af7): two native observations reporting
  # different node_ids for the same designator+number are upstream
  # identity confusion — rejected at record time.
  def test_conflicting_native_observations_fail_closed
    issue13 = synthetic_issue(node_id: "I_13", number: 13)
    first = { "node_id" => "I_a", "number" => 17, "repository_url" => REPO_DAN_URL }
    second = { "node_id" => "I_b", "number" => 17, "repository_url" => REPO_DAN_URL }

    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [issue13]),
      *deps_routes("ttbc-dev/dan", 13, blocking: [first, second]),
      *assoc_routes(issue_id: "I_13", number: 13, updated_at: issue13["updated_at"])
    ]
    result = build_source(route_list, dependency_policy: native_policy).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "issue_identity_mismatch", result.detail
    assert_equal 0, @transport.count("GET", "#{REPO_DAN_URL}/issues/17")
  end

  # INV-003 (pi R10): a textual edge token must not clobber the node_id
  # expectation a blocking observation recorded — the fetched issue is
  # still bound to that exact identity.
  def test_edge_token_does_not_clobber_blocking_expectation
    combined_policy = Dan::Policy::DependencyPolicy.new(
      strategies: [
        Dan::Policy::DependencyStrategy.new(type: :github_native, section: nil, absent: nil),
        Dan::Policy::DependencyStrategy.new(type: :markdown_section, section: "Dependencies", absent: :unknown)
      ],
      completed_state_reasons: ["completed"]
    )
    issue13 = synthetic_issue(node_id: "I_13", number: 13,
                              body: "## Dependencies\n\n- [ ] #17\n")
    blocking_item = { "node_id" => "I_blocker", "number" => 17, "repository_url" => REPO_DAN_URL }
    fetched17 = synthetic_issue(node_id: "I_wrong", number: 17)

    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [issue13]),
      *deps_routes("ttbc-dev/dan", 13, blocking: [blocking_item]),
      *assoc_routes(issue_id: "I_13", number: 13, updated_at: issue13["updated_at"]),
      { "method" => "GET", "url" => "#{REPO_DAN_URL}/issues/17",
        "responses" => [ok_response(fetched17)] }
    ]
    result = build_source(route_list, dependency_policy: combined_policy).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "issue_identity_mismatch", result.detail
  end

  # INV-011 / INV-016: recorded native blocked_by secondary read fetches
  # in-scope targets (#12, #23) and never the out-of-scope cli/cli#15366.
  def test_recorded_native_secondary_read_fixture
    result = build_source(routes("source-native-secondary-read"), dependency_policy: native_policy).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value

    assert_equal [12, 16, 23], snapshot.issues.map(&:display_number).sort
    assert_equal 1, @transport.count("GET", "#{REPO_DAN_URL}/issues/12")
    assert_equal 1, @transport.count("GET", "#{REPO_DAN_URL}/issues/23")
    urls = @transport.requests.map { |request| request["url"] }
    refute(urls.any? { |url| url.include?("cli/cli") })
    assert_equal [REPO_DAN_ID], snapshot.scope.map(&:repository)
    assert snapshot.complete

    issue16 = snapshot.issues.find { |issue| issue.display_number == 16 }
    targets = snapshot.dependencies.select { |edge| edge.source == issue16.identity }
    resolved_numbers = targets.filter_map { |edge| edge.target && edge.target.issue }
    assert_equal %w[I_sec12 I_sec23], resolved_numbers.sort
    foreign = targets.find { |edge| edge.target_ref == "cli/cli#15366" }
    refute_nil foreign
    assert_nil foreign.target
  end

  # INV-016 / INV-001: native blocking items produce reverse dependency refs
  # only for in-scope issues; out-of-scope items are never fetched or
  # assigned opaque identities.
  def test_native_blocking_out_of_scope_items_never_fetched
    rest16 = fixture("rest-issue-16")
    rest12 = fixture("rest-issue-12")
    foreign_item = {
      "node_id" => "I_kwDODKw3uc8AAAABo8Lj_w", "number" => 15366,
      "repository_url" => "https://api.github.com/repos/cli/cli"
    }
    in_scope_item = {
      "node_id" => rest12["node_id"], "number" => 12, "repository_url" => REPO_DAN_URL
    }
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [rest16, rest12]),
      *deps_routes("ttbc-dev/dan", 16, blocked: [], blocking: [in_scope_item, foreign_item]),
      *deps_routes("ttbc-dev/dan", 12, blocked: [], blocking: []),
      *assoc_routes(issue_id: rest16["node_id"], number: 16, updated_at: rest16["updated_at"]),
      *assoc_routes(issue_id: rest12["node_id"], number: 12, updated_at: rest12["updated_at"])
    ]
    result = build_source(route_list, dependency_policy: native_policy).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value
    assert snapshot.complete

    issue16 = snapshot.issues.find { |issue| issue.display_number == 16 }
    issue12 = snapshot.issues.find { |issue| issue.display_number == 12 }
    reverse = snapshot.dependencies.find do |edge|
      edge.source == issue12.identity && edge.target == issue16.identity
    end
    refute_nil reverse, "blocking item must map to reverse edge 12 -> 16"
    assert_equal "github_native", reverse.origin
    assert_equal 1, snapshot.dependencies.length
    urls = @transport.requests.map { |request| request["url"] }
    refute(urls.any? { |url| url.include?("cli/cli") })
  end

  # INV-016 (FIND-001): the same in-scope native dependency reported from
  # both directions (X blocked_by Y and Y blocking X) collapses to one edge.
  def test_native_edge_reported_from_both_directions_yields_single_edge
    rest16 = fixture("rest-issue-16")
    rest12 = fixture("rest-issue-12")
    item12 = { "node_id" => rest12["node_id"], "number" => 12, "repository_url" => REPO_DAN_URL }
    item16 = { "node_id" => rest16["node_id"], "number" => 16, "repository_url" => REPO_DAN_URL }
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [rest16, rest12]),
      *deps_routes("ttbc-dev/dan", 16, blocked: [item12], blocking: []),
      *deps_routes("ttbc-dev/dan", 12, blocked: [], blocking: [item16]),
      *assoc_routes(issue_id: rest16["node_id"], number: 16, updated_at: rest16["updated_at"]),
      *assoc_routes(issue_id: rest12["node_id"], number: 12, updated_at: rest12["updated_at"])
    ]
    result = build_source(route_list, dependency_policy: native_policy).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value
    assert_equal 1, snapshot.dependencies.length
    edge = snapshot.dependencies.first
    assert_equal rest16["node_id"], edge.source.issue
    assert_equal rest12["node_id"], edge.target.issue
    assert_equal "github_native", edge.origin
  end

  # INV-016 (FIND-002): an in-scope blocking item whose repository_url
  # differs in case from the canonical authorized name is still in scope
  # and is not silently dropped.
  def test_native_blocking_item_with_case_variant_repository_url_is_still_in_scope
    rest16 = fixture("rest-issue-16")
    rest12 = fixture("rest-issue-12")
    case_variant = {
      "node_id" => rest12["node_id"], "number" => 12,
      "repository_url" => "https://api.github.com/repos/TTBC-DEV/DAN"
    }
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [rest16, rest12]),
      *deps_routes("ttbc-dev/dan", 16, blocked: [], blocking: [case_variant]),
      *deps_routes("ttbc-dev/dan", 12, blocked: [], blocking: []),
      *assoc_routes(issue_id: rest16["node_id"], number: 16, updated_at: rest16["updated_at"]),
      *assoc_routes(issue_id: rest12["node_id"], number: 12, updated_at: rest12["updated_at"])
    ]
    result = build_source(route_list, dependency_policy: native_policy).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value
    reverse = snapshot.dependencies.find do |edge|
      edge.source.issue == rest12["node_id"] && edge.target && edge.target.issue == rest16["node_id"]
    end
    refute_nil reverse, "case-variant in-scope blocking item must not be dropped"
  end

  # INV-016 (FIND-007): a reverse blocking item naming an in-scope source
  # issue that is not yet observed is fetched as a secondary read, and the
  # reverse dependency resolves.
  def test_reverse_blocking_unobserved_in_scope_source_is_secondary_fetched
    rest16 = fixture("rest-issue-16")
    sec23 = synthetic_issue(node_id: "I_blocker23", number: 23,
                            body: "## Goal\n\nsynthetic blocker\n")
    item23 = { "node_id" => "I_blocker23", "number" => 23, "repository_url" => REPO_DAN_URL }
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [rest16]),
      *deps_routes("ttbc-dev/dan", 16, blocked: [], blocking: [item23]),
      { "method" => "GET", "url" => "#{REPO_DAN_URL}/issues/23",
        "responses" => [ok_response(sec23)] },
      *deps_routes("ttbc-dev/dan", 23),
      *assoc_routes(issue_id: rest16["node_id"], number: 16, updated_at: rest16["updated_at"]),
      *assoc_routes(issue_id: "I_blocker23", number: 23, updated_at: sec23["updated_at"])
    ]
    result = build_source(route_list, dependency_policy: native_policy).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value
    assert_equal [16, 23], snapshot.issues.map(&:display_number).sort
    assert_equal 1, @transport.count("GET", "#{REPO_DAN_URL}/issues/23")
    edge = snapshot.dependencies.find do |dependency|
      dependency.source.issue == "I_blocker23" && dependency.target &&
        dependency.target.issue == rest16["node_id"]
    end
    refute_nil edge, "reverse dependency 23 -> 16 must resolve after secondary fetch"
    assert snapshot.complete
  end

  # INV-016 (FIND-008): a blocked_by native item whose repository_url
  # differs in case from the canonical authorized name still resolves to
  # the observed in-scope target.
  def test_blocked_by_case_variant_repository_url_resolves_in_scope
    rest16 = fixture("rest-issue-16")
    rest12 = fixture("rest-issue-12")
    case_variant = {
      "node_id" => rest12["node_id"], "number" => 12,
      "repository_url" => "https://api.github.com/repos/TTBC-DEV/DAN"
    }
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [rest16, rest12]),
      *deps_routes("ttbc-dev/dan", 16, blocked: [case_variant], blocking: []),
      *deps_routes("ttbc-dev/dan", 12),
      *assoc_routes(issue_id: rest16["node_id"], number: 16, updated_at: rest16["updated_at"]),
      *assoc_routes(issue_id: rest12["node_id"], number: 12, updated_at: rest12["updated_at"])
    ]
    result = build_source(route_list, dependency_policy: native_policy).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value
    edge = snapshot.dependencies.find do |dependency|
      dependency.source.issue == rest16["node_id"] && dependency.target &&
        dependency.target.issue == rest12["node_id"]
    end
    refute_nil edge, "case-variant blocked_by item must resolve to the observed target"
    assert_equal 1, snapshot.dependencies.length
    assert snapshot.complete
  end

  # INV-003 (shadow a2d6500): extraction matches repository designators
  # case-sensitively, so a case-variant Markdown reference is never
  # secondary-fetched and stays an unresolved edge instead of failing the
  # whole observation on a 404.
  def test_case_variant_markdown_reference_is_not_secondary_fetched
    payload = synthetic_issue(
      node_id: "I_case_ref", number: 16,
      body: "## Dependencies\n\n- [ ] TTBC-DEV/DAN#12\n"
    )
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [payload]),
      *assoc_routes(issue_id: payload["node_id"], number: 16, updated_at: payload["updated_at"])
    ]
    result = build_source(route_list, dependency_policy: markdown_policy).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value
    assert_equal 0, @transport.count("GET", "#{REPO_DAN_URL}/issues/12")
    assert_equal 1, snapshot.dependencies.length
    edge = snapshot.dependencies.first
    assert_nil edge.target
    assert_equal "TTBC-DEV/DAN#12", edge.target_ref
    assert snapshot.complete
  end

  # INV-003 (pi FIND-001): extraction matches designators exactly, so a
  # case-variant reference stays unresolved even when the target issue is
  # already observed.
  def test_case_variant_markdown_reference_to_observed_issue_stays_unresolved
    observed12 = synthetic_issue(node_id: "I_observed12", number: 12, body: "## Goal\n\nx\n")
    payload = synthetic_issue(
      node_id: "I_case_ref2", number: 16,
      body: "## Dependencies\n\n- [ ] TTBC-DEV/DAN#12\n"
    )
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [payload, observed12]),
      *assoc_routes(issue_id: payload["node_id"], number: 16, updated_at: payload["updated_at"]),
      *assoc_routes(issue_id: observed12["node_id"], number: 12, updated_at: observed12["updated_at"])
    ]
    result = build_source(route_list, dependency_policy: markdown_policy).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value
    assert_equal [12, 16], snapshot.issues.map(&:display_number).sort
    assert_equal 1, snapshot.dependencies.length
    edge = snapshot.dependencies.first
    assert_nil edge.target
    assert_equal "TTBC-DEV/DAN#12", edge.target_ref
    assert_equal 0, @transport.count("GET", "#{REPO_DAN_URL}/issues/12")
  end

  # INV-001 (shadow 57208463): a Link header carrying non-ASCII bytes
  # under a binary encoding tag fails closed instead of raising
  # Encoding::CompatibilityError out of observe. A value that cannot
  # decode as UTF-8 is corrupt transport evidence caught at the header
  # fold (malformed_header, like a bad name) before Link parsing; the
  # Link-level malformed_link detail covers decodable but corrupt
  # headers.
  def test_binary_link_header_fails_closed_without_exception
    binary_next = ("<https://api.github.com/repos/ttbc-dev/dan/issues?after=" + 0xFF.chr + ">; rel=\"next\"").b
    route_list = replace_route(
      routes("source-transcript-happy"), "/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: { "link" => binary_next })]
    )
    result = build_source(route_list).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "malformed_header", result.detail

    # A binary-tagged but ASCII-only Link header still paginates.
    ascii_binary = "<https://api.github.com/repos/ttbc-dev/dan/issues/12>; rel=\"next\"".b
    routes_ascii = replace_route(
      routes("source-transcript-happy"), "/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: { "link" => ascii_binary })]
    )
    follow = replace_route(
      routes_ascii, "/issues/12", [ok_response(fixture("rest-issue-12"))]
    )
    # /issues/12 route replaces the dependencies route url fragment match;
    # rebuild with explicit secondary-free transcript instead.
    followed = build_source(routes_ascii).observe
    # Without a route for the next page the observation fails closed, but
    # the pagination URL itself was accepted (unexpected_request, not
    # malformed_link).
    assert_equal "unexpected_request", followed.detail

    # INV-001 (shadow f8a933eb): a Link header tagged with a
    # non-ASCII-compatible encoding fails closed the same way — before
    # the encoding-safe view, strip/split raised
    # Encoding::CompatibilityError.
    utf16_next = "<https://api.github.com/repos/ttbc-dev/dan/issues>; rel=\"next\"".encode(Encoding::UTF_16LE)
    route_list = replace_route(
      routes("source-transcript-happy"), "/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: { "link" => utf16_next })]
    )
    result = build_source(route_list).observe
    refute result.ok?
    assert_equal "malformed_link", result.detail
  end

  # INV-002 (shadow f8a933eb): a foreign-tagged endCursor fails closed as
  # malformed_page_info instead of raising Encoding::CompatibilityError
  # inside valid_id?; an accepted cursor is emitted as a normalized UTF-8
  # string.
  def test_pagination_cursor_rejects_foreign_tagged_ids
    pagination = Dan::Adapters::GitHub::Pagination

    [
      "abc".encode(Encoding::UTF_16LE),
      ("abc" + 0xFF.chr).b
    ].each do |cursor|
      result = pagination.next_cursor("hasNextPage" => true, "endCursor" => cursor)
      refute result.ok?
      assert_equal "malformed_page_info", result.detail
    end

    result = pagination.next_cursor("hasNextPage" => true, "endCursor" => "abc".b)
    assert result.ok?
    assert_equal "abc", result.value
    assert_equal Encoding::UTF_8, result.value.encoding
  end

  # INV-004 (shadow f8a933eb): a wire full_name that only matches the
  # authorized name under Unicode case folding (the Kelvin sign U+212A
  # folds to "k") is rejected as repository_identity_invalid instead of
  # flowing unvalidated into later request URLs.
  def test_full_name_case_fold_lookalike_fails_closed
    route_list = [
      meta_route("ttbc-dev/k",
                 responses: [ok_response({ "node_id" => REPO_DAN_ID,
                                           "full_name" => "ttbc-dev/K" })])
    ]
    result = build_source(route_list, repositories: ["ttbc-dev/k"]).observe
    refute result.ok?
    assert_equal "repository_identity_invalid", result.detail
    assert_equal 1, @transport.requests.length
    assert_equal "#{API_BASE}/repos/ttbc-dev/k", @transport.requests.first["url"]
  end

  # INV-005 (shadow f8a933eb): retry-after / x-ratelimit-reset header
  # values tagged with a non-ASCII-compatible encoding are ignored
  # (treated as absent) instead of raising Encoding::CompatibilityError;
  # the adapter falls back to the bounded backoff wait.
  def test_foreign_tagged_retry_headers_are_ignored
    cases = failure_cases
    list_ok = ok_response([fixture("rest-issue")])
    retryable = cases["429"].merge(
      "headers" => {
        "retry-after" => "5".encode(Encoding::UTF_16LE),
        "x-ratelimit-remaining" => "0",
        "x-ratelimit-reset" => "9999999999".encode(Encoding::UTF_16LE)
      }
    )
    route_list = replace_route(
      routes("source-transcript-happy"), "/issues?state=all",
      [retryable, list_ok]
    )
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(
      route_list, clock: clock, sleeper: sleeper, max_retries: 1
    ).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal [0.5], sleeper.waits
  end

  # INV-003 (shadow 57208463): a retry that cannot fit the request budget
  # reports budget_exhausted immediately without sleeping, and a future
  # deadline does not turn it into deadline_exceeded.
  def test_retry_budget_exhaustion_reports_without_sleeping
    cases = failure_cases
    list_ok = ok_response([fixture("rest-issue")])
    # Two requests fit: repo metadata + the first (failed) list attempt.
    # The retry cannot fit the budget and must be reported without a wait
    # (before the fix, the adapter slept Retry-After seconds first).
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all",
                               [cases["429"], list_ok])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    result = build_source(
      route_list, clock: clock, sleeper: sleeper, max_retries: 2,
      max_requests: 2, deadline_epoch: CLOCK_TIME.to_f + 60
    ).observe
    assert_equal "budget_exhausted", result.detail
    assert_empty sleeper.waits
    assert_equal 2, @transport.requests.length
    assert_equal CLOCK_TIME, clock.now
    assert_equal 1, @transport.count("GET", "#{REPO_DAN_URL}/issues?state=all&per_page=100")

    # The same holds for 5xx retries.
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all",
                               [cases["500"], list_ok])
    clock = FakeClock.new(CLOCK_TIME)
    sleeper = FakeSleeper.new(clock)
    server = build_source(
      route_list, clock: clock, sleeper: sleeper, max_retries: 2,
      max_requests: 2, deadline_epoch: CLOCK_TIME.to_f + 60
    ).observe
    assert_equal "budget_exhausted", server.detail
    assert_empty sleeper.waits
    assert_equal 2, @transport.requests.length
  end

  # INV-004 (shadow 57208463): every 5xx status is retried with backoff and
  # mapped to server_error; unexpected_status is reserved for unhandled
  # non-5xx statuses.
  def test_all_5xx_statuses_retry_and_map_to_server_error
    list_ok = ok_response([fixture("rest-issue")])
    [501, 505, 507, 520, 599].each do |status|
      retryable = { "status" => status, "headers" => { "content-type" => "application/json" }, "body" => {} }
      route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all",
                                 [retryable, list_ok])
      clock = FakeClock.new(CLOCK_TIME)
      sleeper = FakeSleeper.new(clock)
      result = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 1).observe
      assert result.ok?, "#{status}: #{result.failure_code} #{result.detail}"
      assert_equal [0.5], sleeper.waits, status

      route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all", [retryable])
      clock = FakeClock.new(CLOCK_TIME)
      sleeper = FakeSleeper.new(clock)
      exhausted = build_source(route_list, clock: clock, sleeper: sleeper, max_retries: 0).observe
      assert_equal "server_error", exhausted.detail, status
    end

    # A non-5xx unhandled status stays unexpected_status.
    teapot = { "status" => 418, "headers" => { "content-type" => "application/json" }, "body" => {} }
    route_list = replace_route(routes("source-transcript-happy"), "/issues?state=all", [teapot])
    result = build_source(route_list, max_retries: 2).observe
    assert_equal "unexpected_status", result.detail
  end

  # INV-004 (shadow a2d6500): snapshot scope keeps canonical owner/name
  # order even when opaque repository ids sort in the opposite order.
  def test_scope_preserves_canonical_name_order_over_opaque_id_order
    route_list = [
      meta_route("ttbc-dev/dan", repo_id: "R_aaa"),
      meta_route("cli/cli", repo_id: "R_zzz"),
      list_route("ttbc-dev/dan", []),
      list_route("cli/cli", [])
    ]
    result = build_source(
      route_list, repositories: ["ttbc-dev/dan", "cli/cli"], dependency_policy: native_policy
    ).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal %w[R_zzz R_aaa], result.value.scope.map(&:repository)
    assert_equal [{ "host" => "github.com", "repository" => "R_zzz" },
                  { "host" => "github.com", "repository" => "R_aaa" }],
                 result.value.to_h["scope"]
  end

  # INV-005 / INV-014 (FIND-004): snapshot issue and dependency edge bounds
  # fail closed with a fixed detail.
  def test_issue_and_dependency_bounds_fail_closed
    issues = Array.new(4097) do |index|
      {
        "node_id" => "I_bound_#{index}", "number" => index + 1,
        "repository_url" => REPO_DAN_URL
      }
    end
    over_issues = build_source(
      [meta_route("ttbc-dev/dan"), list_route("ttbc-dev/dan", issues)]
    ).observe
    refute over_issues.ok?
    assert_equal "source_unavailable", over_issues.failure_code
    assert_equal "issue_limit_exceeded", over_issues.detail

    lines = Array.new(8193) { |index| "- other/repo##{index + 1}" }.join("\n")
    body = "## Dependencies\n\n" + lines + "\n"
    payload = synthetic_issue(node_id: "I_many_edges", number: 1, body: body)
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [payload]),
      *assoc_routes(issue_id: payload["node_id"], number: 1, updated_at: payload["updated_at"])
    ]
    over_edges = build_source(route_list, dependency_policy: markdown_policy).observe
    refute over_edges.ok?
    assert_equal "source_unavailable", over_edges.failure_code
    assert_equal "dependency_limit_exceeded", over_edges.detail
  end

  # INV-013: changed or deleted issues during observation fail closed.
  def test_changed_or_deleted_issue_fails_closed
    rest12 = fixture("rest-issue-12")
    pr40 = { "id" => "PR_x", "number" => 40, "state" => "OPEN", "isDraft" => false, "merged" => false }

    variants = {
      "issue_changed" => rest12["updated_at"].sub("58Z", "59Z"),
      "issue_identity_mismatch" => nil
    }
    changed_updated_at = variants["issue_changed"]
    base = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [rest12]),
      *deps_routes("ttbc-dev/dan", 12)
    ]

    routes_changed = base + assoc_routes(
      issue_id: rest12["node_id"], number: 12, updated_at: changed_updated_at, closing_nodes: [pr40]
    )
    changed = build_source(routes_changed).observe
    refute changed.ok?
    assert_equal "source_unavailable", changed.failure_code
    assert_equal "issue_changed", changed.detail

    routes_id = base + assoc_routes(
      issue_id: "I_other", number: 12, updated_at: rest12["updated_at"]
    )
    id_mismatch = build_source(routes_id).observe
    assert_equal "issue_identity_mismatch", id_mismatch.detail

    routes_number = base + [
      { "method" => "POST", "url" => GRAPHQL_URL,
        "match" => { "query_includes" => "closedByPullRequestsReferences" },
        "responses" => [ok_response(graphql_body(REPO_DAN_ID, rest12["node_id"], 13,
                                                 rest12["updated_at"],
                                                 "closedByPullRequestsReferences", [],
                                                 { "hasNextPage" => false, "endCursor" => nil }))] },
      { "method" => "POST", "url" => GRAPHQL_URL,
        "match" => { "query_includes" => "timelineItems" },
        "responses" => [ok_response(graphql_body(REPO_DAN_ID, rest12["node_id"], 13,
                                                 rest12["updated_at"],
                                                 "timelineItems", [],
                                                 { "hasNextPage" => false, "endCursor" => nil }))] }
    ]
    number_mismatch = build_source(routes_number).observe
    assert_equal "issue_identity_mismatch", number_mismatch.detail

    routes_repo = base + assoc_routes(
      issue_id: rest12["node_id"], number: 12, updated_at: rest12["updated_at"], repo_id: "R_other"
    )
    repo_mismatch = build_source(routes_repo).observe
    assert_equal "issue_identity_mismatch", repo_mismatch.detail

    # Deleted issue: GraphQL issue null or errors NOT_FOUND.
    null_body = { "data" => { "repository" => { "id" => REPO_DAN_ID, "issue" => nil } } }
    routes_null = base + [
      { "method" => "POST", "url" => GRAPHQL_URL,
        "match" => { "query_includes" => "closedByPullRequestsReferences" },
        "responses" => [ok_response(null_body)] },
      { "method" => "POST", "url" => GRAPHQL_URL,
        "match" => { "query_includes" => "timelineItems" },
        "responses" => [ok_response(null_body)] }
    ]
    null_result = build_source(routes_null).observe
    assert_equal "issue_unavailable", null_result.detail

    # Secondary read 404 / changed number / foreign repository_url.
    sec16 = synthetic_issue(node_id: "I_src16", number: 16,
                            body: "## Dependencies\n\n- [ ] #12\n")
    secondary_base = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [sec16]),
      *assoc_routes(issue_id: "I_src16", number: 16, updated_at: sec16["updated_at"])
    ]
    routes_404 = secondary_base + [
      { "method" => "GET", "url" => "#{REPO_DAN_URL}/issues/12",
        "responses" => [failure_cases["404"]] }
    ]
    deleted = build_source(routes_404, dependency_policy: markdown_policy).observe
    refute deleted.ok?
    assert_equal "source_unavailable", deleted.failure_code
    assert_equal "not_found", deleted.detail

    changed_payload = synthetic_issue(node_id: "I_sec12", number: 13)
    routes_changed_number = secondary_base + [
      { "method" => "GET", "url" => "#{REPO_DAN_URL}/issues/12",
        "responses" => [ok_response(changed_payload)] }
    ]
    changed_number = build_source(routes_changed_number, dependency_policy: markdown_policy).observe
    assert_equal "issue_identity_mismatch", changed_number.detail

    foreign_payload = synthetic_issue(
      node_id: "I_sec12", number: 12, repository_url: "https://api.github.com/repos/cli/cli"
    )
    routes_foreign = secondary_base + [
      { "method" => "GET", "url" => "#{REPO_DAN_URL}/issues/12",
        "responses" => [ok_response(foreign_payload)] }
    ]
    foreign = build_source(routes_foreign, dependency_policy: markdown_policy).observe
    assert_equal "issue_identity_mismatch", foreign.detail
  end

  # INV-002 (shadow 088c48df): the wire repository_url must be ASCII
  # modulo ASCII case — unrestricted downcase folds Unicode lookalikes
  # (Kelvin sign U+212A -> 'k') onto the authorized URL and would bind a
  # mismatched payload to the authorized repository identity.
  def test_repository_url_case_fold_lookalike_fails_closed
    # "ttbc-dev/dan\k" folds to the authorized "ttbc-dev/dank" under
    # unrestricted downcase; without the ascii_only? guard the payload
    # is accepted and bound to the authorized repository.
    lookalike = synthetic_issue(
      node_id: "I_kelvin", number: 12,
      repository_url: "https://api.github.com/repos/ttbc-dev/dan\u212A"
    )
    route_list = [
      meta_route("ttbc-dev/dank"),
      list_route("ttbc-dev/dank", [lookalike])
    ]
    result = build_source(route_list, repositories: ["ttbc-dev/dank"]).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "issue_identity_mismatch", result.detail
  end

  # INV-003 (shadow 088c48df): RFC 8288 section 3.3 compares registered
  # relation types case-insensitively — rel="NEXT" must still follow the
  # next page instead of silently truncating the backlog.
  def test_rest_pagination_rel_is_case_insensitive
    page2 = "https://api.github.com/repositories/1494394752/issues?state=all&per_page=100&after=CURSOR1"
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "link" => "<#{page2}>; rel=\"NEXT\""
      })]
    )
    result = build_source(route_list).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal [12, 13], result.value.issues.map(&:display_number).sort
    assert_equal 1, @transport.count("GET", page2)

    # HTAB is legal OWS (RFC 7230): a header using tab around the part
    # separator still parses instead of failing malformed.
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "link" => "<#{page2}>\t; rel=\"next\""
      })]
    )
    result = build_source(route_list).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal [12, 13], result.value.issues.map(&:display_number).sort

    # An absolute-URI relation type is a valid (non-next) rel value:
    # the grammar check rejects corruption, not legitimate extension
    # relations.
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "link" => "<#{page2}>; rel=\"next\", <https://api.github.com/y>; rel=\"https://docs.example/rel\""
      })]
    )
    result = build_source(route_list).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal [12, 13], result.value.issues.map(&:display_number).sort
  end

  # INV-002 (shadow 2637ef4f): RFC 8288 link-param permits BWS around
  # `=` and additional parameters — a valid header in any of these
  # forms must be followed, not failed as malformed_link.
  def test_link_param_grammar_accepts_rfc8288_forms
    page2 = "https://api.github.com/repositories/1494394752/issues?state=all&per_page=100&after=CURSOR1"
    [
      "<#{page2}> ; rel = \"next\"",
      "<#{page2}>; rel=\"next\"; title=\"x\"",
      "<#{page2}>; foo=bar; rel=\"next\"",
      "<#{page2}>; REL=\"next\"",
      "<#{page2}>; title=\"a;b\"; rel=\"next\"",
      "<#{page2}>; rel=next;rel=\"last\"",
      # A comma inside a quoted-string value does not split link-values.
      "<#{page2}>; title=\"a, <b\"; rel=\"next\""
    ].each do |header|
      route_list = replace_route(
        routes("source-pagination-rest"),
        "/repos/ttbc-dev/dan/issues?state=all",
        [ok_response([fixture("rest-issue")], headers: { "link" => header })]
      )
      result = build_source(route_list).observe
      assert result.ok?, "#{header.inspect}: #{result.failure_code} #{result.detail}"
      assert_equal [12, 13], result.value.issues.map(&:display_number).sort, header.inspect
    end
  end

  # INV-002 (shadow 65f143aa): a comma is a legal RFC 3986 sub-delim
  # inside the angle-bracket URI-Reference — splitting on it turns a
  # valid rel=next header into malformed_link and truncates the read.
  def test_link_comma_inside_uri_reference_is_followed
    comma_page2 = "https://api.github.com/repositories/1494394752/issues?state=all&per_page=100&after=CURSOR1,C2"
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "link" => "<#{comma_page2}>; rel=\"next\""
      })]
    )
    route_list << { "method" => "GET", "url" => comma_page2, "responses" => [ok_response(
      [synthetic_issue(node_id: "I_page2", number: 31)]
    )] }
    route_list.concat(deps_routes("ttbc-dev/dan", 31))
    route_list.concat(assoc_routes(issue_id: "I_page2", number: 31, updated_at: "2026-12-18T15:27:09Z"))
    result = build_source(route_list).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal [13, 31], result.value.issues.map(&:display_number).sort
    assert_equal 1, @transport.count("GET", comma_page2)

    # A comma inside <...> next to a quoted-string parameter carrying
    # its own comma: the top-level split stays at the real separator.
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "link" => "<#{comma_page2}>; title=\"a, b\"; rel=\"next\""
      })]
    )
    route_list << { "method" => "GET", "url" => comma_page2, "responses" => [ok_response(
      [synthetic_issue(node_id: "I_page2", number: 31)]
    )] }
    route_list.concat(deps_routes("ttbc-dev/dan", 31))
    route_list.concat(assoc_routes(issue_id: "I_page2", number: 31, updated_at: "2026-12-18T15:27:09Z"))
    result = build_source(route_list).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal [13, 31], result.value.issues.map(&:display_number).sort

    # An unclosed angle bracket still fails closed rather than absorbing
    # the rest of the header.
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "link" => "<#{comma_page2}; rel=\"next\""
      })]
    )
    result = build_source(route_list).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "malformed_link", result.detail
  end

  # INV-003 (shadow 2637ef4f): an injected transport is a public
  # constructor option returning HTTP headers under any capitalization —
  # a `Link` header must still be followed instead of silently ending
  # pagination on the first page.
  def test_pagination_follows_mixed_case_response_headers
    page2 = "https://api.github.com/repositories/1494394752/issues?state=all&per_page=100&after=CURSOR1"
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "Link" => "<#{page2}>; rel=\"next\"", "Content-Type" => "application/json"
      })]
    )
    result = build_source(route_list, transport: VerbatimHeaderTransport.new(route_list)).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal [12, 13], result.value.issues.map(&:display_number).sort
    assert_equal 1, @transport.count("GET", page2)

    # Case-variant duplicate names carry repeated field values, which
    # combine on comma (RFC 9110 5.2) — folding must not lose the next
    # link either side carried.
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "Link" => "<#{page2}>; rel=\"next\"", "LINK" => "<https://api.github.com/y>; rel=\"last\""
      })]
    )
    result = build_source(route_list, transport: VerbatimHeaderTransport.new(route_list)).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal 1, @transport.count("GET", page2)

    # A header name outside the field-name grammar is corrupt evidence,
    # not an absent header — it fails instead of truncating the read.
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        ("Lin" + 0xC3.chr + "k").b => "<#{page2}>; rel=\"next\""
      })]
    )
    result = build_source(route_list, transport: VerbatimHeaderTransport.new(route_list)).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "malformed_header", result.detail
  end

  # INV-003 (shadow 65f143aa): header VALUES get the same UTF-8 view
  # normalization as names — a foreign-tagged value from an injected
  # transport must not raise Encoding::CompatibilityError when
  # case-variant duplicates concatenate on comma, and invalid bytes are
  # corrupt evidence that fails closed like a bad name.
  def test_header_values_use_utf8_views
    page2 = "https://api.github.com/repositories/1494394752/issues?state=all&per_page=100&after=CURSOR1"

    # Valid ASCII bytes under a foreign tag normalize and still paginate.
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "Link" => "<#{page2}>; rel=\"next\"",
        "Content-Type" => "application/json".dup.force_encoding(Encoding::UTF_16LE)
      })]
    )
    result = build_source(route_list, transport: VerbatimHeaderTransport.new(route_list)).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal [12, 13], result.value.issues.map(&:display_number).sort

    # Case-variant duplicates concatenate values under mismatched tags:
    # normalization must happen before the comma-join, not after.
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "Link" => "<#{page2}>; rel=\"next\"",
        "LINK" => "<https://api.github.com/y>; rel=\"last\"".dup.force_encoding(Encoding::UTF_16LE)
      })]
    )
    result = build_source(route_list, transport: VerbatimHeaderTransport.new(route_list)).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    assert_equal [12, 13], result.value.issues.map(&:display_number).sort
    assert_equal 1, @transport.count("GET", page2)

    # A value with invalid UTF-8 bytes is corrupt evidence, not a
    # silently-dropped header.
    route_list = replace_route(
      routes("source-pagination-rest"),
      "/repos/ttbc-dev/dan/issues?state=all",
      [ok_response([fixture("rest-issue")], headers: {
        "link" => ("<#{page2}>; rel=\"next\"" + 0xFF.chr).b
      })]
    )
    result = build_source(route_list, transport: VerbatimHeaderTransport.new(route_list)).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "malformed_header", result.detail
  end

  # INV-002 (shadow acdd2c76): a repeated continuation token means upstream
  # is replaying pages; all three pagination loops fail promptly with the
  # fixed malformed detail instead of accumulating duplicates until the
  # request budget is exhausted.
  def test_pagination_rejects_repeated_continuation_tokens
    page1 = "#{REPO_DAN_URL}/issues?state=all&per_page=100"
    page2 = "https://api.github.com/repositories/1494394752/issues?state=all&per_page=100&after=CURSOR1"

    # REST: page 2's Link points back at the already-followed page-1 URL.
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [fixture("rest-issue")], headers: {
        "link" => "<#{page2}>; rel=\"next\""
      }),
      { "method" => "GET", "url" => page2, "responses" => [ok_response(
        [synthetic_issue(node_id: "I_page2", number: 31)],
        headers: { "link" => "<#{page1}>; rel=\"next\"" }
      )] }
    ]
    result = build_source(route_list).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "malformed_link", result.detail
    assert_equal 1, @transport.count("GET", page1)
    assert_equal 1, @transport.count("GET", page2)

    # GraphQL: pageInfo returns an endCursor that was already followed.
    issue = synthetic_issue(node_id: "I_cycle", number: 21)
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [issue]),
      *deps_routes("ttbc-dev/dan", 21),
      *assoc_routes(issue_id: "I_cycle", number: 21, updated_at: issue["updated_at"],
                    closing_pages: [
                      { after: nil, nodes: [],
                        page_info: { "hasNextPage" => true, "endCursor" => "C1" } },
                      { after: "C1", nodes: [],
                        page_info: { "hasNextPage" => true, "endCursor" => "C1" } }
                    ])
    ]
    result = build_source(route_list).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "malformed_page_info", result.detail
    closing = @transport.requests.count do |request|
      request["body"] && request["body"].include?("closedByPullRequestsReferences")
    end
    assert_equal 2, closing

    # REST dependencies (paginated_array): blocked_by page 2 links back to
    # the already-followed page-1 URL.
    deps_page1 = "#{REPO_DAN_URL}/issues/21/dependencies/blocked_by?per_page=100"
    deps_page2 = "#{deps_page1}&after=CURSOR1"
    issue = synthetic_issue(node_id: "I_deps_cycle", number: 21)
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [issue]),
      *assoc_routes(issue_id: "I_deps_cycle", number: 21, updated_at: issue["updated_at"]),
      { "method" => "GET", "url" => deps_page1, "responses" => [ok_response(
        [], headers: { "link" => "<#{deps_page2}>; rel=\"next\"" }
      )] },
      { "method" => "GET", "url" => deps_page2, "responses" => [ok_response(
        [], headers: { "link" => "<#{deps_page1}>; rel=\"next\"" }
      )] }
    ]
    result = build_source(route_list).observe
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "malformed_link", result.detail
    assert_equal 1, @transport.count("GET", deps_page1)
    assert_equal 1, @transport.count("GET", deps_page2)
  end

  # INV-014: extraction unresolved marks coverage.dependencies incomplete and
  # complete false while still emitting a schema-valid snapshot.
  def test_extraction_unresolved_marks_dependency_coverage_incomplete
    payload = synthetic_issue(node_id: "I_unresolved", number: 9, body: "## Goal\n\nx\n")
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [payload]),
      *assoc_routes(issue_id: payload["node_id"], number: 9, updated_at: payload["updated_at"])
    ]
    result = build_source(route_list, dependency_policy: markdown_policy(absent: :unknown)).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    snapshot = result.value
    refute snapshot.complete
    assert_equal :complete, snapshot.coverage.issues
    assert_equal :incomplete, snapshot.coverage.dependencies
    assert_equal :complete, snapshot.coverage.in_flight
    assert_empty Dan::Schema.check_ref("dan.snapshot/v1", snapshot.to_h)
  end

  # INV-015: missing revision and body/digest stay null (UNKNOWN), never
  # fabricated; the issue stays unbound.
  def test_missing_revision_and_digest_stay_unknown
    payload = {
      "node_id" => "I_missing", "number" => 7, "title" => "Synthetic",
      "state" => "open", "labels" => [], "repository_url" => REPO_DAN_URL
    }
    route_list = [
      meta_route("ttbc-dev/dan"),
      list_route("ttbc-dev/dan", [payload]),
      *deps_routes("ttbc-dev/dan", 7),
      *assoc_routes(issue_id: "I_missing", number: 7, updated_at: nil)
    ]
    result = build_source(route_list).observe
    assert result.ok?, "#{result.failure_code} #{result.detail}"
    issue = result.value.issues.first
    assert_nil issue.revision
    assert_nil issue.body
    assert_nil issue.content_digest
    refute_predicate issue, :proposal_bound?
    assert_includes issue.missing_facts, :revision
    assert_includes issue.missing_facts, :content_digest
    assert_includes issue.missing_facts, :body
  end

  # INV-002: repository identity validation and duplicate detection.
  def test_repository_identity_and_duplicates_fail_closed
    missing = build_source(
      [meta_route("ttbc-dev/dan", responses: [ok_response({ "full_name" => "ttbc-dev/dan" })])]
    ).observe
    assert_equal "repository_identity_invalid", missing.detail

    mismatch = build_source(
      [meta_route("ttbc-dev/dan", responses: [ok_response({ "node_id" => REPO_DAN_ID, "full_name" => "ttbc-dev/other" })])]
    ).observe
    assert_equal "repository_identity_invalid", mismatch.detail

    duplicate_repos = build_source(
      [
        meta_route("ttbc-dev/dan", repo_id: REPO_DAN_ID),
        meta_route("cli/cli", repo_id: REPO_DAN_ID)
      ],
      repositories: ["ttbc-dev/dan", "cli/cli"]
    ).observe
    refute duplicate_repos.ok?
    assert_equal "source_unavailable", duplicate_repos.failure_code
    assert_equal "duplicate_repository_identity", duplicate_repos.detail

    rest12 = fixture("rest-issue-12")
    duplicate_issue = build_source(
      [meta_route("ttbc-dev/dan"), list_route("ttbc-dev/dan", [rest12, rest12])]
    ).observe
    assert_equal "duplicate_issue", duplicate_issue.detail

    changed_identity = rest12.merge("node_id" => "I_other_same_number")
    duplicate_number = build_source(
      [meta_route("ttbc-dev/dan"), list_route("ttbc-dev/dan", [rest12, changed_identity])]
    ).observe
    assert_equal "duplicate_issue", duplicate_number.detail
  end

  # INV-014: canonical ordering makes the snapshot digest independent of
  # the order in which repositories are supplied.
  def test_snapshot_is_deterministic_across_input_order
    dan_issue = fixture("rest-issue-12")
    cli_issue = synthetic_issue(
      node_id: "I_cli_1", number: 1, repository_url: REPO_CLI_URL
    )
    route_list = [
      meta_route("ttbc-dev/dan", repo_id: REPO_DAN_ID),
      meta_route("cli/cli", repo_id: REPO_CLI_ID),
      list_route("ttbc-dev/dan", [dan_issue]),
      list_route("cli/cli", [cli_issue]),
      *deps_routes("ttbc-dev/dan", 12),
      *deps_routes("cli/cli", 1),
      *assoc_routes(issue_id: dan_issue["node_id"], number: 12, updated_at: dan_issue["updated_at"]),
      *assoc_routes(issue_id: "I_cli_1", number: 1, updated_at: cli_issue["updated_at"],
                    repo_id: REPO_CLI_ID)
    ]
    first = build_source(route_list, repositories: ["ttbc-dev/dan", "cli/cli"]).observe
    assert first.ok?, "#{first.failure_code} #{first.detail}"
    second = build_source(route_list, repositories: ["cli/cli", "ttbc-dev/dan"]).observe
    assert second.ok?, "#{second.failure_code} #{second.detail}"
    assert_equal first.value.digest, second.value.digest
    assert_equal [REPO_CLI_ID, REPO_DAN_ID].sort, first.value.scope.map(&:repository)
    assert_equal 2, first.value.issues.length
  end

  # INV-017: only fixed read-only REST GETs and read-only GraphQL queries
  # are issued; no mutation or write endpoint exists.
  def test_only_read_only_requests_are_issued
    build_source(routes("source-transcript-happy")).observe
    build_source(routes("source-secondary-read"), dependency_policy: markdown_policy).observe
    refute_empty @transport.requests
    @transport.requests.each do |request|
      method = request["method"]
      url = request["url"]
      if method == "GET"
        assert url.start_with?(API_BASE + "/"), url
        assert_match(%r{\Ahttps://api\.github\.com/repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/|\?|\z)}, url)
      else
        assert_equal "POST", method
        assert_equal GRAPHQL_URL, url
        parsed = JSON.parse(request["body"])
        query = parsed["query"]
        assert_includes [Source::CLOSING_QUERY, Source::TIMELINE_QUERY], query
        refute_includes query.downcase, "mutation"
      end
    end
  end

  # INV-003: the explicit token never leaks into a snapshot or failure
  # detail; it is only carried in the Authorization header.
  def test_token_never_leaks_in_results
    happy = build_source(routes("source-transcript-happy")).observe
    assert happy.ok?
    refute_includes JSON.generate(happy.value.to_h), TOKEN

    unauthorized = build_source([meta_route("ttbc-dev/dan", responses: [failure_cases["401"]])]).observe
    refute unauthorized.ok?
    refute_includes unauthorized.detail.to_s, TOKEN

    @transport.requests.each do |request|
      request["headers"].each do |key, value|
        if key == "Authorization"
          assert_equal "Bearer #{TOKEN}", value
        else
          refute_includes value.to_s, TOKEN
        end
      end
    end
  end

  # INV-019: repeated observe calls on one adapter instance use fresh
  # per-call state and reset the request budget.
  def test_adapter_reuse_resets_budget_and_state
    source = build_source(routes("source-transcript-happy"), max_requests: 10)
    first = source.observe
    assert first.ok?, "#{first.failure_code} #{first.detail}"
    second = source.observe
    assert second.ok?, "#{second.failure_code} #{second.detail}"
    assert_equal first.value.digest, second.value.digest
    assert_equal 20, @transport.requests.length
  end
end
