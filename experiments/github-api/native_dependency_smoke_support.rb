# frozen_string_literal: true

# Pure helpers and request-recording transport wrapper for the issue #62
# native dependency smoke script.
require_relative "../native-artifacts/github_smoke_support"

module NativeDependencySmoke
  REPOSITORY_PATH = %r{\A/repos/([^/]+/[^/]+)(?:/|\z)}
  GRAPHQL_PATH = "/graphql"
  OTHER_TARGET = "(other)"
  EXPECTED_INCOMPLETE_RUN = "both_absent_unknown"

  # Wraps a GitHub transport and records only method-agnostic URL paths,
  # never credentials, headers, request bodies or query strings.
  class RecordingTransport
    attr_reader :paths

    def initialize(inner)
      @inner = inner
      @paths = []
    end

    def get(url:, headers:)
      record(url)
      @inner.get(url: url, headers: headers)
    end

    def post_json(url:, headers:, body:)
      record(url)
      @inner.post_json(url: url, headers: headers, body: body)
    end

    def summary
      targets = Hash.new(0)
      @paths.each do |path|
        if (match = REPOSITORY_PATH.match(path))
          targets[match[1]] += 1
        elsif path == GRAPHQL_PATH
          targets["graphql"] += 1
        else
          targets[OTHER_TARGET] += 1
        end
      end
      {
        "total" => @paths.length,
        "by_target" => targets.sort.to_h
      }
    end

    private

    def record(url)
      @paths << NativeDependencySmoke.sanitize_request_path(url)
    end
  end

  module_function

  def sanitize_request_path(url)
    text = url.to_s.sub(%r{\A[a-zA-Z][a-zA-Z0-9+.-]*://}, "")
    first_delimiter = text.index(/[\/?#]/)
    return "/" if first_delimiter.nil? || text[first_delimiter] != "/"

    path = text[first_delimiter..].split(/[?#]/, 2).first
    path.nil? || path.empty? ? "/" : path
  end

  def edge_signature(edge, include_origin:)
    base = [
      edge["source_issue"],
      edge["target_issue"],
      edge["target_ref"]
    ]
    include_origin ? base + [edge["origin"]] : base
  end

  # Ruby's Array#<=> yields nil when nil and a String are compared, which
  # makes Array#sort raise ArgumentError. Encode each position into a total
  # order (nil sorts before any String) so resolved and unresolved edge
  # signatures can always be compared.
  def sorted_signatures(signatures)
    signatures.sort_by do |signature|
      signature.map { |value| value.nil? ? [0, ""] : [1, value.to_s] }
    end
  end

  def signatures_equal?(left, right, include_origin:)
    sorted_signatures(left.map { |edge| edge_signature(edge, include_origin: include_origin) }) ==
      sorted_signatures(right.map { |edge| edge_signature(edge, include_origin: include_origin) })
  end

  # The expected absent: unknown run must fail selection with
  # incomplete_observation; a success there means the fail-closed behavior
  # regressed. Any other selection failure is unexpected for the exit-code
  # contract.
  def unexpected_selection_failure?(run_name, selection)
    failure = selection["failure"]
    if run_name == EXPECTED_INCOMPLETE_RUN
      return failure.nil? || failure["reason_code"].to_s != "incomplete_observation"
    end

    !failure.nil?
  end

  # The native/markdown consistency gate is resolved-edge equality ignoring
  # origin. all_edges_equal_ignoring_origin stays diagnostic: native-only can
  # legitimately observe unresolved out-of-scope edges that markdown
  # absent: empty does not emit (documented live fixture). An empty hash means
  # a comparison run itself failed, which already clears all_ok.
  def consistency_ok?(consistency)
    consistency.empty? || consistency["resolved_edges_equal_ignoring_origin"] == true
  end

  # Fail closed: an invalid snapshot or a leaked token must clear all_ok even
  # when the observation and selection themselves succeeded.
  def snapshot_ok?(schema_valid:, token_leaked:)
    schema_valid == true && token_leaked == false
  end

  def failure_summary(failure_code:, detail:, token:, requests:)
    raw_detail = detail.to_s
    {
      "status" => "failed",
      "failure_code" => failure_code,
      "detail" => NativeArtifactSmoke.sanitize_failure_detail(raw_detail, token),
      "requests" => requests,
      "token_leaked" => raw_detail.include?(token)
    }
  end

  def run_record(status:, transport:, fields:)
    {"status" => status, "requests" => transport.summary}.merge(fields)
  end
end
