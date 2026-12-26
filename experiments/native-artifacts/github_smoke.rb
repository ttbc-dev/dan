#!/usr/bin/env ruby
# frozen_string_literal: true

# Read-only clean-runtime GitHub observation smoke for issue #20.
#
#   github_smoke.rb [owner/name] < token-file
#
# Reads one explicit credential line from stdin (so clean-runtime `env -i`
# runs need no credential environment variable), runs one authenticated
# read-only Dan::Adapters::GitHub::Source observation and prints one
# sanitized JSON summary. The token is never printed. The default
# dependency strategy is the Markdown Dependencies section used by the
# recorded live smoke.
#
# Exit codes: 0 = observation succeeded, 1 = observation failed,
# 64 = usage error.

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require "dan"
require "json"
require_relative "github_smoke_support"

Dan::Schema.configure_executable(
  program_name: $PROGRAM_NAME,
  search_path: ENV.fetch("PATH", "")
)

repo = ARGV[0] || "ttbc-dev/dan"
unless ARGV.length <= 1 &&
       repo.match?(%r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z})
  warn "usage: github_smoke.rb [owner/name] < token-file"
  exit 64
end

token = $stdin.gets
token = token.nil? ? nil : token.strip
unless token.is_a?(String) && !token.empty?
  warn "github_smoke.rb: explicit credential line required on stdin"
  exit 64
end

policy = Dan::Policy::DependencyPolicy.new(
  strategies: [
    Dan::Policy::DependencyStrategy.new(
      type: :markdown_section, section: "Dependencies", absent: :empty
    )
  ],
  completed_state_reasons: ["completed"]
)

source = Dan::Adapters::GitHub::Source.new(
  token: token, repositories: [repo], dependency_policy: policy,
  max_requests: 1000, max_retries: 1
)
result = source.observe

if result.ok?
  snapshot = result.value
  serialized = JSON.generate(snapshot.to_h)
  summary = {
    "status" => "ok",
    "complete" => snapshot.complete,
    "coverage" => {
      "issues" => snapshot.coverage.issues.to_s,
      "dependencies" => snapshot.coverage.dependencies.to_s,
      "in_flight" => snapshot.coverage.in_flight.to_s
    },
    "scope" => snapshot.scope.map { |r| { "host" => r.host, "repository" => r.repository } },
    "issues_count" => snapshot.issues.length,
    "dependencies_count" => snapshot.dependencies.length,
    "digest" => snapshot.digest,
    "schema_valid" => Dan::Schema.check_ref("dan.snapshot/v1", snapshot.to_h).empty?,
    "token_leaked" => serialized.include?(token)
  }
  $stdout.write(JSON.generate(summary))
  $stdout.write("\n")
  exit 0
else
  raw_detail = result.detail.to_s
  summary = {
    "status" => "failed",
    "failure_code" => result.failure_code,
    "detail" => NativeArtifactSmoke.sanitize_failure_detail(raw_detail, token),
    "token_leaked" => raw_detail.include?(token)
  }
  $stdout.write(JSON.generate(summary))
  $stdout.write("\n")
  exit 1
end
