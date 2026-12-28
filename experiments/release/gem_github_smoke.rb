#!/usr/bin/env ruby
# frozen_string_literal: true

# Verification-only GitHub read-only observation smoke for the installed
# Dan gem. Unlike experiments/native-artifacts/github_smoke.rb this file has
# no source-checkout load path: it activates and loads the installed gem so
# the run exercises the actual packaged Ruby distribution. The script is run
# through Ruby with an explicit script path, so `$PROGRAM_NAME` already
# carries a separator and Dan::Schema.schema_root would use it as-is; the
# explicit configure_executable call records the same schema-resolution
# inputs as the native driver.
#
#   ruby gem_github_smoke.rb [owner/name] < token-file
#
# Reads one credential line from stdin; prints one sanitized JSON summary.
# Exit codes: 0 = observation succeeded, 1 = observation failed,
# 64 = usage error.

gem "dan", "= 0.1.0"
require "dan"
require "json"

Dan::Schema.configure_executable(
  program_name: $PROGRAM_NAME,
  search_path: ENV.fetch("PATH", "")
)

repo = ARGV[0] || "ttbc-dev/dan"
unless ARGV.length <= 1 &&
       repo.match?(%r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z})
  warn "usage: gem_github_smoke.rb [owner/name] < token-file"
  exit 64
end

token = $stdin.gets
token = token.nil? ? nil : token.strip
unless token.is_a?(String) && !token.empty?
  warn "gem_github_smoke.rb: explicit credential line required on stdin"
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
    "schema_root" => Dan::Schema.schema_root,
    "schema_valid" => Dan::Schema.check_ref("dan.snapshot/v1", snapshot.to_h).empty?,
    "token_leaked" => serialized.include?(token)
  }
  $stdout.write(JSON.generate(summary))
  $stdout.write("\n")
  exit 0
else
  raw_detail = result.detail.to_s
  sanitized = token.empty? ? raw_detail : raw_detail.gsub(token, "[REDACTED]")
  summary = {
    "status" => "failed",
    "failure_code" => result.failure_code,
    "detail" => sanitized,
    "token_leaked" => raw_detail.include?(token)
  }
  $stdout.write(JSON.generate(summary))
  $stdout.write("\n")
  exit 1
end
