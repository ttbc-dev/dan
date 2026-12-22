# frozen_string_literal: true

# Read-only live smoke for the GitHub source adapter (issue #14).
#
#   ruby experiments/github-api/source_smoke.rb <owner/name> [--native]
#
# Uses the ambient `gh` credential via `gh auth token` (never printed) and
# runs one read-only observation through Dan::Adapters::GitHub::Source.
# Prints a sanitized JSON summary (no token, headers or issue bodies).
# Exit codes: 0 = observation succeeded, 1 = observation failed, 64 = usage.

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require "dan"
require "json"
require "open3"

repo = ARGV[0]
unless repo.is_a?(String) && repo.match?(%r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}) &&
       ARGV.length <= 2 && (ARGV.length == 1 || ARGV[1] == "--native")
  warn "usage: source_smoke.rb <owner/name> [--native]"
  exit 64
end

token, status = Open3.capture2("gh", "auth", "token")
unless status.success? && !token.strip.empty?
  warn "gh auth token unavailable"
  exit 1
end

strategies = []
if ARGV[1] == "--native"
  strategies << Dan::Policy::DependencyStrategy.new(type: :github_native, section: nil, absent: nil)
else
  strategies << Dan::Policy::DependencyStrategy.new(type: :markdown_section, section: "Dependencies", absent: :empty)
end
policy = Dan::Policy::DependencyPolicy.new(
  strategies: strategies, completed_state_reasons: ["completed"]
)

source = Dan::Adapters::GitHub::Source.new(
  token: token.strip, repositories: [repo], dependency_policy: policy,
  max_requests: 500, max_retries: 1
)
result = source.observe

if result.ok?
  snapshot = result.value
  summary = {
    "status" => "ok",
    "observed_at" => snapshot.observed_at,
    "source" => { "adapter" => snapshot.source.adapter, "version" => snapshot.source.version },
    "scope" => snapshot.scope.map { |r| { "host" => r.host, "repository" => r.repository } },
    "complete" => snapshot.complete,
    "coverage" => {
      "issues" => snapshot.coverage.issues.to_s,
      "dependencies" => snapshot.coverage.dependencies.to_s,
      "in_flight" => snapshot.coverage.in_flight.to_s
    },
    "digest" => snapshot.digest,
    "issues" => snapshot.issues.map do |issue|
      {
        "display_number" => issue.display_number,
        "issue" => issue.identity.issue,
        "revision" => issue.revision,
        "content_digest" => issue.content_digest,
        "state" => issue.state.to_s,
        "state_reason" => issue.state_reason,
        "labels_count" => issue.labels ? issue.labels.length : nil,
        "in_flight_count" => issue.in_flight ? issue.in_flight.length : nil,
        "proposal_bound" => issue.proposal_bound?,
        "missing_facts" => issue.missing_facts.map(&:to_s)
      }
    end,
    "dependencies_count" => snapshot.dependencies.length,
    "resolved_edges" => snapshot.dependencies.count { |edge| !edge.target.nil? },
    "unresolved_edges" => snapshot.dependencies.count { |edge| edge.target.nil? },
    "schema_valid" => Dan::Schema.check_ref("dan.snapshot/v1", snapshot.to_h).empty?,
    "token_leaked" => JSON.generate(snapshot.to_h).include?(token.strip)
  }
  puts JSON.pretty_generate(summary)
  exit 0
else
  puts JSON.pretty_generate({
    "status" => "failed",
    "failure_code" => result.failure_code,
    "detail" => result.detail,
    "token_leaked" => result.detail.to_s.include?(token.strip)
  })
  exit 1
end
