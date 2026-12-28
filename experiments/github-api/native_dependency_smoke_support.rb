# frozen_string_literal: true

# Pure helpers and request-recording transport wrapper for the issue #62
# native dependency smoke script.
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

  # The expected absent: unknown run intentionally fails selection with
  # incomplete_observation. Any other selection failure is unexpected for
  # the exit-code contract.
  def unexpected_selection_failure?(run_name, selection)
    failure = selection["failure"]
    return false if failure.nil?

    !(run_name == EXPECTED_INCOMPLETE_RUN &&
      failure["reason_code"] == "incomplete_observation")
  end
end
