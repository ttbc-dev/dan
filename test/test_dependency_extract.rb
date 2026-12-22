# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestDependencyExtract < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)
  REPO_A = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets").freeze
  REPO_B = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/parts").freeze
  REPO_OUT = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "ghost/private").freeze

  def scope
    [REPO_A, REPO_B]
  end

  def policy(strategies)
    Dan::Policy::DependencyPolicy.new(
      strategies: strategies, completed_state_reasons: ["completed"]
    )
  end

  def markdown_strategy(absent: :empty, section: "Dependencies")
    Dan::Policy::DependencyStrategy.new(type: :markdown_section, section: section, absent: absent)
  end

  def native_strategy
    Dan::Policy::DependencyStrategy.new(type: :github_native, section: nil, absent: nil)
  end

  def issue(repo:, number:, body:, ident: "I_x", state: :open, state_reason: nil)
    Dan::Domain::Issue.new(
      ref: Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(repository: repo, issue: ident),
        display_number: number
      ),
      revision: "rev-1", content_digest: "ab" * 32, title: "t", body: body,
      labels: [], milestone: nil, state: state, state_reason: state_reason,
      created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z",
      in_flight: []
    )
  end

  def extract(issues, pol, native_refs = [])
    Dan::Dependency::Extract.run(issues: issues, scope: scope, policy: pol, native_refs: native_refs)
  end

  def identity(repo, ident)
    Dan::Domain::IssueIdentity.new(repository: repo, issue: ident)
  end

  def native_ref(source, host, repo, number, raw)
    Dan::Dependency::Extract::NativeRef.new(
      source: source, host: host, repository: repo, number: number, raw: raw
    )
  end

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, "dependency", name)))
  end

  def decode_fixture(name)
    data = fixture(name)
    issues = data["issues"].map do |entry|
      ref = Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(
          repository: Dan::Domain::RepositoryRef.new(host: entry["repository"]["host"], repository: entry["repository"]["repository"]),
          issue: entry["issue"]
        ),
        display_number: entry["display_number"]
      )
      Dan::Domain::Loader.decode_issue(ref, entry)
    end
    native_refs = data["native_refs"].map do |entry|
      native_ref(
        identity(
          Dan::Domain::RepositoryRef.new(host: entry["source"]["repository"]["host"], repository: entry["source"]["repository"]["repository"]),
          entry["source"]["issue"]
        ),
        entry["host"], entry["repository"], entry["number"], entry["raw"]
      )
    end
    [data, issues, native_refs]
  end

  # INV-003: a bare reference resolves within the source repository.
  def test_bare_reference_resolves_within_source_repository
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- #2", ident: "I_src")
    target = issue(repo: REPO_A, number: 2, body: "x", ident: "I_tgt")
    result = extract([source, target], policy([markdown_strategy]))

    assert_equal 1, result.edges.length
    edge = result.edges.first
    assert_equal identity(REPO_A, "I_tgt"), edge.target
    assert_nil edge.target_ref
    assert_equal "markdown_section:Dependencies", edge.origin
    assert_empty result.unresolved
  end

  # INV-004: a qualified in-scope reference resolves across repositories.
  def test_qualified_reference_resolves_cross_repository
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- acme/parts#7", ident: "I_src")
    target = issue(repo: REPO_B, number: 7, body: "x", ident: "I_tgt")
    result = extract([source, target], policy([markdown_strategy]))

    assert_equal 1, result.edges.length
    assert_equal identity(REPO_B, "I_tgt"), result.edges.first.target
    assert_empty result.unresolved
  end

  # INV-004: a URL reference resolves when host and repository are in
  # scope; the source host is irrelevant for URL tokens.
  def test_url_reference_resolves
    body = "## Dependencies\n\nSee https://github.com/acme/parts/issues/7 first."
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    target = issue(repo: REPO_B, number: 7, body: "x", ident: "I_tgt")
    result = extract([source, target], policy([markdown_strategy]))

    assert_equal 1, result.edges.length
    assert_equal identity(REPO_B, "I_tgt"), result.edges.first.target
    assert_nil result.edges.first.target_ref
  end

  # INV-011: the frozen grammar restricts designators by character set
  # only — repository designators allow `_`, `.`, `-` and hostnames
  # allow `.`, `-` anywhere, including the first character. Tokens
  # starting with those characters are extracted, not silently dropped.
  def test_designators_with_punctuation_leading_characters_extract
    repo_u = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/_parts").freeze
    repo_d = Dan::Domain::RepositoryRef.new(host: "hub.example", repository: "-acme/.parts").freeze
    body = "## Dependencies\n\n- acme/_parts#7\n- https://hub.example/-acme/.parts/issues/3"
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    target_u = issue(repo: repo_u, number: 7, body: "x", ident: "I_u")
    target_d = issue(repo: repo_d, number: 3, body: "x", ident: "I_d")
    result = Dan::Dependency::Extract.run(
      issues: [source, target_u, target_d], scope: scope + [repo_u, repo_d],
      policy: policy([markdown_strategy])
    )

    assert_equal 2, result.edges.length
    assert_equal [identity(repo_u, "I_u"), identity(repo_d, "I_d")],
                 result.edges.map(&:target)
    assert_empty result.unresolved
  end

  # INV-011: the hostname charset also permits a leading `.`/`-` — a URL
  # on such a host is extracted and resolved like any other.
  def test_url_host_with_punctuation_leading_character_extracts
    repo_h = Dan::Domain::RepositoryRef.new(host: "-hub.example", repository: "acme/widgets").freeze
    body = "## Dependencies\n\n- https://-hub.example/acme/widgets/issues/3"
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    target = issue(repo: repo_h, number: 3, body: "x", ident: "I_h")
    result = Dan::Dependency::Extract.run(
      issues: [source, target], scope: scope + [repo_h],
      policy: policy([markdown_strategy])
    )

    assert_equal 1, result.edges.length
    assert_equal identity(repo_h, "I_h"), result.edges.first.target
    assert_empty result.unresolved
  end

  # The frozen grammar bounds designators by character set only — no
  # undocumented length cap. Designators longer than the old 100/254
  # limits still extract and resolve while the raw token fits the
  # 512-byte target_ref bound.
  def test_long_designators_extract_and_resolve
    long_repo = "acme/" + ("r" * 150)
    long_host = ("h" * 260) + ".example"
    repo_q = Dan::Domain::RepositoryRef.new(host: "github.com", repository: long_repo).freeze
    repo_u = Dan::Domain::RepositoryRef.new(host: long_host, repository: "acme/widgets").freeze
    body = "## Dependencies\n\n- #{long_repo}#7\n- https://#{long_host}/acme/widgets/issues/3"
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    target_q = issue(repo: repo_q, number: 7, body: "x", ident: "I_q")
    target_u = issue(repo: repo_u, number: 3, body: "x", ident: "I_u")
    result = Dan::Dependency::Extract.run(
      issues: [source, target_q, target_u], scope: scope + [repo_q, repo_u],
      policy: policy([markdown_strategy])
    )

    assert_equal 2, result.edges.length
    assert_equal [identity(repo_q, "I_q"), identity(repo_u, "I_u")],
                 result.edges.map(&:target)
    assert_empty result.unresolved
  end

  # The 512-byte retention bound still applies to designator tokens:
  # a raw past it is unrepresentable evidence, not an edge.
  def test_oversize_designator_token_becomes_unresolved_evidence
    body = "## Dependencies\n\n- acme/#{'r' * 600}#7"
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    result = extract([source], policy([markdown_strategy]))

    assert_empty result.edges
    assert_equal 1, result.unresolved.length
    assert_equal "reference_unrepresentable", result.unresolved.first.reason_code
  end

  # INV-004: references outside the authorized scope are never resolved
  # and never broaden the observation — the raw token is retained.
  def test_out_of_scope_designator_stays_unresolved
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- ghost/private#9", ident: "I_src")
    result = extract([source], policy([markdown_strategy]))

    assert_equal 1, result.edges.length
    edge = result.edges.first
    assert_nil edge.target
    assert_equal "ghost/private#9", edge.target_ref
    assert_empty result.unresolved
  end

  # INV-004: a URL on a host outside the scope stays unresolved.
  def test_out_of_scope_url_host_stays_unresolved
    body = "## Dependencies\n\n- https://gitlab.example/acme/widgets/issues/2"
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    target = issue(repo: REPO_A, number: 2, body: "x", ident: "I_tgt")
    result = extract([source, target], policy([markdown_strategy]))

    assert_equal 1, result.edges.length
    assert_nil result.edges.first.target
    assert_empty result.unresolved
  end

  # INV-003: an in-scope reference to an unobserved number is retained.
  def test_dangling_in_scope_reference_is_retained
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- #99", ident: "I_src")
    result = extract([source], policy([markdown_strategy]))

    assert_equal 1, result.edges.length
    assert_nil result.edges.first.target
    assert_equal "#99", result.edges.first.target_ref
  end

  # INV-003: an ambiguous number (two observed issues sharing it) cannot
  # resolve and retains the raw token.
  def test_ambiguous_display_number_is_retained
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- #2", ident: "I_src")
    first = issue(repo: REPO_A, number: 2, body: "x", ident: "I_a")
    second = issue(repo: REPO_A, number: 2, body: "x", ident: "I_b")
    result = extract([source, first, second], policy([markdown_strategy]))

    assert_equal 1, result.edges.length
    assert_nil result.edges.first.target
    assert_equal "#2", result.edges.first.target_ref
  end

  # INV-003: malformed attempts (#0, overlong digit runs) are retained
  # as unresolved edges, never dropped.
  def test_malformed_numbers_are_retained
    body = "## Dependencies\n\n- #0\n- #99999999999\n- acme/widgets#0"
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    result = extract([source], policy([markdown_strategy]))

    assert_equal 3, result.edges.length
    assert result.edges.all? { |edge| edge.target.nil? }
    assert_equal ["#0", "#99999999999", "acme/widgets#0"], result.edges.map(&:target_ref)
    assert_empty result.unresolved
  end

  # FIND-001: URL-form malformed numbers (zero, overlong) are retained as
  # unresolved edges with the whole raw URL as target_ref.
  def test_malformed_url_number_is_retained
    body = "## Dependencies\n\n- https://github.com/acme/widgets/issues/0\n- https://github.com/acme/widgets/issues/99999999999"
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    result = extract([source], policy([markdown_strategy]))

    assert_equal 2, result.edges.length
    assert result.edges.all? { |edge| edge.target.nil? }
    assert_equal ["https://github.com/acme/widgets/issues/0",
                  "https://github.com/acme/widgets/issues/99999999999"],
                 result.edges.map(&:target_ref)
    assert_empty result.unresolved
  end

  # Leading-zero digit runs are malformed attempts, never normalized into a
  # different display number.
  def test_leading_zero_number_is_retained_as_malformed
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- #007", ident: "I_src")
    target = issue(repo: REPO_A, number: 7, body: "x", ident: "I_7")
    result = extract([source, target], policy([markdown_strategy]))

    assert_equal 1, result.edges.length
    assert_nil result.edges.first.target
    assert_equal "#007", result.edges.first.target_ref
  end

  # FIND-002: a NativeRef shape violation is a boundary programming error
  # (ArgumentError), distinct from data failures that become evidence.
  def test_native_ref_with_non_string_raw_raises
    source = issue(repo: REPO_A, number: 1, body: "x", ident: "I_src")
    refs = [native_ref(source.identity, "github.com", "acme/widgets", 2, nil)]
    error = assert_raises(ArgumentError) do
      extract([source], policy([native_strategy]), refs)
    end
    assert_equal "NativeRef#raw must be a String", error.message
  end

  # INV-020: raw bytes that are not valid UTF-8 are a data failure —
  # retained as unrepresentable evidence, not a regexp encoding error.
  def test_native_ref_with_invalid_utf8_raw_becomes_unresolved_evidence
    source = issue(repo: REPO_A, number: 1, body: "x", ident: "I_src")
    refs = [native_ref(source.identity, "github.com", "acme/widgets", nil, "\xFF\xFE".b)]
    result = extract([source], policy([native_strategy]), refs)

    assert_empty result.edges
    assert_equal 1, result.unresolved.length
    assert_equal "reference_unrepresentable", result.unresolved.first.reason_code
    assert_equal "I_src", result.unresolved.first.source.issue
    # The raw token is retained as evidence verbatim — the UTF-8 copy
    # used for the representability check does not replace it.
    assert_same refs.first.raw, result.unresolved.first.reference
  end

  # INV-020: canonical sorting compares raw tokens bytewise regardless
  # of their Ruby encoding tag — mixed ASCII-8BIT and UTF-8 references
  # retain deterministic canonical order and never raise a comparison
  # error.
  def test_mixed_encoding_references_sort_bytewise
    source = issue(repo: REPO_A, number: 1, body: "x", ident: "I_src")

    edge_refs = [
      native_ref(source.identity, "github.com", "acme/widgets", nil, "\u3042".b),
      native_ref(source.identity, "github.com", "acme/widgets", nil, "\u3044")
    ]
    forward_edges = extract([source], policy([native_strategy]), edge_refs)
    backward_edges = extract([source], policy([native_strategy]), edge_refs.reverse)
    assert_equal 2, forward_edges.edges.length
    assert_equal forward_edges.edges.map(&:target_ref),
                 backward_edges.edges.map(&:target_ref)
    assert forward_edges.edges.all? { |edge| edge.target.nil? }

    unresolved_refs = [
      native_ref(source.identity, "github.com", "acme/widgets", nil, "\u3042" * 300),
      native_ref(source.identity, "github.com", "acme/widgets", nil, ("\u3044" * 300).b)
    ]
    forward_unresolved = extract([source], policy([native_strategy]), unresolved_refs)
    backward_unresolved = extract([source], policy([native_strategy]), unresolved_refs.reverse)
    assert_equal 2, forward_unresolved.unresolved.length
    assert_equal forward_unresolved.unresolved.map(&:reference),
                 backward_unresolved.unresolved.map(&:reference)

    # Same bytes under different encoding tags tie on the byte key; the
    # encoding-name tiebreaker keeps order deterministic in both directions.
    same_bytes_utf8 = "\u3042" * 300
    same_bytes_binary = same_bytes_utf8.b
    tie_refs = [
      native_ref(source.identity, "github.com", "acme/widgets", nil, same_bytes_utf8),
      native_ref(source.identity, "github.com", "acme/widgets", nil, same_bytes_binary)
    ]
    forward_tie = extract([source], policy([native_strategy]), tie_refs)
    backward_tie = extract([source], policy([native_strategy]), tie_refs.reverse)
    assert_equal forward_tie.unresolved.map { |entry| entry.reference.encoding.name },
                 backward_tie.unresolved.map { |entry| entry.reference.encoding.name }
  end

  # INV-003: a token too large for the dan.snapshot/v1 target_ref bound
  # becomes unresolved evidence instead of an edge.
  def test_oversize_token_becomes_unresolved_evidence
    body = "## Dependencies\n\n- #" + ("9" * 600)
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    result = extract([source], policy([markdown_strategy]))

    assert_empty result.edges
    assert_equal 1, result.unresolved.length
    assert_equal "reference_unrepresentable", result.unresolved.first.reason_code
    assert_equal "I_src", result.unresolved.first.source.issue
  end

  # INV-002: an absent section under absent: empty on an observed body
  # proves no dependencies.
  def test_absent_section_empty_contract
    source = issue(repo: REPO_A, number: 1, body: "## Objective\n\nNothing.", ident: "I_src")
    result = extract([source], policy([markdown_strategy(absent: :empty)]))

    assert_empty result.edges
    assert_empty result.unresolved
  end

  # INV-002: an absent section under absent: unknown is retained
  # evidence, never a silent empty graph.
  def test_absent_section_unknown_contract
    source = issue(repo: REPO_A, number: 1, body: "## Objective\n\nNothing.", ident: "I_src")
    result = extract([source], policy([markdown_strategy(absent: :unknown)]))

    assert_empty result.edges
    assert_equal 1, result.unresolved.length
    assert_equal "section_absent", result.unresolved.first.reason_code
    assert_equal "Dependencies", result.unresolved.first.reference
  end

  # INV-002: an unobserved body can never prove absence — one
  # body_unobserved entry regardless of how many Markdown strategies run.
  def test_unobserved_body_is_retained_once
    source = issue(repo: REPO_A, number: 1, body: nil, ident: "I_src")
    pol = policy([markdown_strategy(absent: :empty), markdown_strategy(absent: :empty, section: "Blocks")])
    result = extract([source], pol)

    assert_empty result.edges
    assert_equal 1, result.unresolved.length
    assert_equal "body_unobserved", result.unresolved.first.reason_code
  end

  # INV-007: references inside fenced code blocks and HTML comments are
  # not extracted.
  def test_fenced_and_commented_references_are_ignored
    body = "## Dependencies\n\n```\n#2\n```\n\n<!-- #3 -->\n\n- #4"
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    target = issue(repo: REPO_A, number: 4, body: "x", ident: "I_tgt")
    result = extract([source, target], policy([markdown_strategy]))

    assert_equal 1, result.edges.length
    assert_equal identity(REPO_A, "I_tgt"), result.edges.first.target
  end

  # Documented limitations: references inside headings and pull-request
  # URLs are not dependency tokens (headings are structure; /pull/ URLs
  # are in-flight facts, not issue dependencies).
  def test_heading_and_pull_url_references_are_not_extracted
    body = "## Dependencies\n\n- #4\n### Blocked by #2\n\n- https://github.com/acme/widgets/pull/2"
    source = issue(repo: REPO_A, number: 1, body: body, ident: "I_src")
    fourth = issue(repo: REPO_A, number: 4, body: "x", ident: "I_4")
    second = issue(repo: REPO_A, number: 2, body: "x", ident: "I_2")
    result = extract([source, fourth, second], policy([markdown_strategy]))

    assert_equal 1, result.edges.length
    assert_equal identity(REPO_A, "I_4"), result.edges.first.target
    assert_empty result.unresolved
  end

  # INV-003: native records resolve through the same index; duplicate
  # identical records collapse to one edge.
  def test_native_refs_resolve_and_dedupe
    source = issue(repo: REPO_A, number: 1, body: "x", ident: "I_src")
    target = issue(repo: REPO_A, number: 2, body: "x", ident: "I_tgt")
    refs = [
      native_ref(source.identity, "github.com", "acme/widgets", 2, "acme/widgets#2"),
      native_ref(source.identity, "github.com", "acme/widgets", 2, "acme/widgets#2")
    ]
    result = extract([source, target], policy([native_strategy]), refs)

    assert_equal 1, result.edges.length
    assert_equal "github_native", result.edges.first.origin
    assert_equal identity(REPO_A, "I_tgt"), result.edges.first.target
  end

  # The same prerequisite expressed by both strategies is retained as two
  # evidenced edges with distinct origins; resolution deduplicates.
  def test_native_and_markdown_prerequisite_is_retained_twice
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- #2", ident: "I_src")
    target = issue(repo: REPO_A, number: 2, body: "x", ident: "I_tgt")
    refs = [native_ref(source.identity, "github.com", "acme/widgets", 2, "acme/widgets#2")]
    result = extract([source, target], policy([native_strategy, markdown_strategy]), refs)

    assert_equal 2, result.edges.length
    assert_equal ["github_native", "markdown_section:Dependencies"], result.edges.map(&:origin).sort
  end

  # A native record whose source is not an observed in-scope issue
  # becomes source_not_observed evidence; it cannot become an edge.
  def test_native_ref_with_unobserved_source_is_retained
    ghost = identity(REPO_A, "I_ghost")
    source = issue(repo: REPO_A, number: 1, body: "x", ident: "I_src")
    target = issue(repo: REPO_A, number: 2, body: "x", ident: "I_tgt")
    refs = [native_ref(ghost, "github.com", "acme/widgets", 2, "acme/widgets#2")]
    result = extract([source, target], policy([native_strategy]), refs)

    assert_empty result.edges
    assert_equal 1, result.unresolved.length
    assert_equal "source_not_observed", result.unresolved.first.reason_code
    assert_equal "acme/widgets#2", result.unresolved.first.reference
  end

  # INV-009: the boundary ArgumentError covers every consumed NativeRef:
  # a shape violation raises even when the ref's source is unobserved.
  def test_native_ref_unobserved_source_with_non_string_raw_raises
    ghost = identity(REPO_A, "I_ghost")
    source = issue(repo: REPO_A, number: 1, body: "x", ident: "I_src")
    refs = [native_ref(ghost, "github.com", "acme/widgets", 2, nil)]
    error = assert_raises(ArgumentError) do
      extract([source], policy([native_strategy]), refs)
    end
    assert_equal "NativeRef#raw must be a String", error.message
  end

  # INV-010: an empty raw cannot be carried as target_ref (the
  # dan.snapshot/v1 id contract requires a non-empty string): it becomes
  # unrepresentable evidence, never an edge — even when the ref's number
  # would resolve.
  def test_native_ref_empty_raw_becomes_unresolved_evidence
    source = issue(repo: REPO_A, number: 1, body: "x", ident: "I_src")
    target = issue(repo: REPO_A, number: 2, body: "x", ident: "I_tgt")
    refs = [native_ref(source.identity, "github.com", "acme/widgets", 2, "")]
    result = extract([source, target], policy([native_strategy]), refs)

    assert_empty result.edges
    assert_equal 1, result.unresolved.length
    assert_equal "reference_unrepresentable", result.unresolved.first.reason_code
    assert_equal "", result.unresolved.first.reference
  end

  # Every emitted edge must satisfy dan.snapshot/v1 — a section
  # name that pushes "markdown_section:<name>" past the $defs/id bound
  # (512 chars / 512 bytes, no control characters) is an invalid
  # configuration rejected fail-closed, never an unvalidatable edge.
  def test_markdown_section_over_origin_bound_rejected
    source = issue(repo: REPO_A, number: 1, body: "x", ident: "I_src")
    bound_section = "S" * 495 # "markdown_section:" (17) + 495 = 512
    ok = extract([source], policy([markdown_strategy(section: bound_section)]))
    assert_empty ok.edges

    error = assert_raises(Dan::Schema::Error) do
      extract([source], policy([markdown_strategy(section: "S" * 496)]))
    end
    assert_includes error.violations.map(&:code),
                    "markdown_section origin violates the dan.snapshot/v1 id bound"

    # The byte bound binds independently of the character bound.
    multibyte = "あ" * 200 # 200 chars but 600 bytes once prefixed
    assert_raises(Dan::Schema::Error) do
      extract([source], policy([markdown_strategy(section: multibyte)]))
    end

    # An injected policy with a control character or a non-String section
    # is rejected the same way — the loader's sectionName grammar never
    # saw it.
    assert_raises(Dan::Schema::Error) do
      extract([source], policy([markdown_strategy(section: "Dep\nDependencies")]))
    end
    assert_raises(Dan::Schema::Error) do
      extract([source], policy([markdown_strategy(section: nil)]))
    end
  end

  # A non-ASCII-compatible section encoding cannot be concatenated into
  # an origin; it is an invalid injected configuration and fails closed
  # with Schema::Error, never Encoding::CompatibilityError.
  def test_markdown_section_non_ascii_encoding_fails_closed
    source = issue(repo: REPO_A, number: 1, body: "x", ident: "I_src")
    utf16 = "Dependencies".encode(Encoding::UTF_16LE)
    error = assert_raises(Dan::Schema::Error) do
      extract([source], policy([markdown_strategy(section: utf16)]))
    end
    assert_includes error.violations.map(&:code),
                    "markdown_section origin violates the dan.snapshot/v1 id bound"
  end

  # Valid UTF-8 bytes tagged ASCII-8BIT are canonicalized to UTF-8 for
  # markup matching and origin construction (the same retagging
  # CanonicalJson applies), so the section still resolves normally.
  def test_markdown_section_ascii_8bit_utf8_bytes_are_canonicalized
    source = issue(repo: REPO_A, number: 1, body: "## テスト\n\n- #2", ident: "I_src")
    target = issue(repo: REPO_A, number: 2, body: "x", ident: "I_tgt")
    result = extract(
      [source, target], policy([markdown_strategy(section: "テスト".b)])
    )
    assert_equal 1, result.edges.length
    edge = result.edges.first
    assert_equal identity(REPO_A, "I_tgt"), edge.target
    assert_equal "markdown_section:テスト", edge.origin
    assert_equal Encoding::UTF_8, edge.origin.encoding

    absent_source = issue(repo: REPO_A, number: 1, body: "## Objective\n\nx", ident: "I_src")
    absent = extract(
      [absent_source], policy([markdown_strategy(section: "テスト".b, absent: :unknown)])
    )
    assert_empty absent.edges
    assert_equal ["section_absent"], absent.unresolved.map(&:reason_code)
    assert_equal Encoding::UTF_8, absent.unresolved.first.reference.encoding
    assert_equal "テスト", absent.unresolved.first.reference
  end

  # No strategies configured: no extraction, no evidence.
  def test_empty_strategy_list_extracts_nothing
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- #2", ident: "I_src")
    result = extract([source], policy([]))

    assert_empty result.edges
    assert_empty result.unresolved
  end

  # INV-005: input permutation never changes the normalized graph.
  def test_permutation_invariance
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- #2\n- acme/parts#7", ident: "I_1")
    a = issue(repo: REPO_A, number: 2, body: "## Dependencies\n\n- #1", ident: "I_2")
    b = issue(repo: REPO_B, number: 7, body: "x", ident: "I_7")
    refs = [native_ref(a.identity, "github.com", "acme/parts", 7, "acme/parts#7")]
    pol = policy([native_strategy, markdown_strategy])

    forward = extract([source, a, b], pol, refs)
    backward = extract([b, a, source], pol, refs.reverse)

    assert_equal forward.edges.map(&:to_h), backward.edges.map(&:to_h)
    assert_equal forward.unresolved.map(&:to_h), backward.unresolved.map(&:to_h)
  end

  # INV-006: extraction never mutates or freezes caller-owned inputs.
  def test_input_immutability
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- #2", ident: "I_src")
    target = issue(repo: REPO_A, number: 2, body: "x", ident: "I_tgt")
    refs = [native_ref(source.identity, "github.com", "acme/widgets", 2, "acme/widgets#2")]
    pol = policy([native_strategy, markdown_strategy])
    inputs = [source, target].map(&:dup)
    original = [source.to_h, target.to_h]
    issue_list = [source, target]
    ref_list = refs.dup
    scope_list = scope.dup

    Dan::Domain.deep_freeze(
      [
        pol.strategies.map { |strategy| [strategy.type, strategy.section, strategy.absent] },
        pol.completed_state_reasons
      ]
    )
    result = Dan::Dependency::Extract.run(
      issues: issue_list, scope: scope_list, policy: pol, native_refs: ref_list
    )
    assert result.edges
    assert_equal original, issue_list.map(&:to_h)
    refute issue_list.frozen?
    refute ref_list.frozen?
    refute scope_list.frozen?
    assert_equal 1, ref_list.length
  end

  # INV-008: native records and Markdown sections describing the same
  # prerequisites yield equivalent normalized graphs (fixtures).
  def test_native_and_markdown_fixtures_yield_equivalent_graphs
    _, native_issues, native_refs = decode_fixture("native-refs.json")
    _, markdown_issues, markdown_native = decode_fixture("markdown-bodies.json")

    native_result = Dan::Dependency::Extract.run(
      issues: native_issues, scope: scope,
      policy: policy([native_strategy]), native_refs: native_refs
    )
    markdown_result = Dan::Dependency::Extract.run(
      issues: markdown_issues, scope: scope,
      policy: policy([markdown_strategy]), native_refs: markdown_native
    )

    pairs = lambda do |result|
      result.edges.map do |edge|
        key = lambda do |ident|
          [ident.repository.host, ident.repository.repository, ident.issue]
        end
        [key.call(edge.source), edge.target && key.call(edge.target)]
      end.sort
    end
    assert_equal pairs.call(native_result), pairs.call(markdown_result)
    assert_empty native_result.unresolved
    assert_empty markdown_result.unresolved
  end

  # Extraction has no Filter input: a target a filter would exclude is
  # still resolved, per "retain authorized target references outside
  # Filter for observation".
  def test_target_outside_filter_is_still_resolved
    source = issue(repo: REPO_A, number: 1, body: "## Dependencies\n\n- #2", ident: "I_src")
    target = issue(repo: REPO_A, number: 2, body: "x", ident: "I_tgt")
    result = extract([source, target], policy([markdown_strategy]))

    assert_equal identity(REPO_A, "I_tgt"), result.edges.first.target
  end

  # Canonical ordering: resolved edges sort by source identity, origin
  # and target; unresolved targets sort after resolved ones.
  def test_canonical_edge_ordering
    late = issue(repo: REPO_A, number: 9, body: "## Dependencies\n\n- #2", ident: "I_9")
    early = issue(repo: REPO_A, number: 2, body: "## Dependencies\n\n- #9\n- #77", ident: "I_2")
    other = issue(repo: REPO_B, number: 7, body: "x", ident: "I_7")
    result = extract([late, early, other], policy([markdown_strategy]))

    keys = result.edges.map do |edge|
      [edge.source.issue, edge.origin, edge.target&.issue, edge.target_ref]
    end
    assert_equal [["I_2", "markdown_section:Dependencies", "I_9", nil],
                  ["I_2", "markdown_section:Dependencies", nil, "#77"],
                  ["I_9", "markdown_section:Dependencies", "I_2", nil]], keys
  end
end
