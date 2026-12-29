# frozen_string_literal: true

# Read-only live smoke for GitHub-native issue dependencies (issue #62).
#
#   ruby experiments/github-api/native_dependency_smoke.rb <owner/name> [--outdir DIR]
#
# Uses the ambient `gh` credential via `gh auth token` (never printed) and
# observes one explicitly named repository four times through
# Dan::Adapters::GitHub::Source: github_native only, markdown_section
# ("Dependencies", absent: empty) only, both strategies together, and both
# strategies with markdown absent: unknown (expected incomplete_observation).
# Prints a sanitized JSON summary (no token, headers or issue bodies) with
# normalized dependency edges, resolver outcomes and selection outcomes
# under a minimal valid config. With --outdir, writes each validated
# snapshot so the CLI can be exercised separately. Each run records the
# transport requests it issued (sanitized paths and counts only).
# Exit codes: 0 = all observations succeeded, selection behaved as expected
# (both_absent_unknown must fail with incomplete_observation), and the
# resolved native/markdown edge sets agree ignoring origin; 1 = an
# observation, consistency gate or unexpected selection failed; 64 = usage.

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require "dan"
require "json"
require "open3"
require_relative "native_dependency_smoke_support"

REPO_PATTERN = %r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}

repo = ARGV[0]
outdir = nil
args = ARGV[1..] || []
until args.empty?
  arg = args.shift
  case arg
  when "--outdir"
    outdir = args.shift
    unless outdir.is_a?(String) && !outdir.empty?
      warn "usage: native_dependency_smoke.rb <owner/name> [--outdir DIR]"
      exit 64
    end
  else
    warn "usage: native_dependency_smoke.rb <owner/name> [--outdir DIR]"
    exit 64
  end
end
unless repo.is_a?(String) && REPO_PATTERN.match?(repo) && repo.length <= 200
  warn "usage: native_dependency_smoke.rb <owner/name> [--outdir DIR]"
  exit 64
end
owner, name = repo.split("/", 2)
if owner == "." || owner == ".." || name == "." || name == ".."
  warn "usage: native_dependency_smoke.rb <owner/name> [--outdir DIR]"
  exit 64
end
if outdir
  require "fileutils"
  FileUtils.mkdir_p(outdir)
end

token, status = Open3.capture2("gh", "auth", "token")
unless status.success? && !token.strip.empty?
  warn "gh auth token unavailable"
  exit 1
end
token = token.strip

def dependency_policy(strategies)
  Dan::Policy::DependencyPolicy.new(
    strategies: strategies, completed_state_reasons: ["completed"]
  )
end

def strategy_spec(strategy)
  if strategy.type == :github_native
    { "type" => "github_native" }
  else
    {
      "type" => "markdown_section",
      "section" => strategy.section,
      "absent" => strategy.absent.to_s
    }
  end
end

def selection_config(strategies)
  {
    "schema" => "dan.config/v1",
    "repository_policy" => {
      "exclusions" => { "labels" => [], "issues" => [] },
      "readiness" => { "allow_empty" => true, "rules" => [] },
      "dependencies" => {
        "strategies" => strategies.map { |s| strategy_spec(s) },
        "completed_state_reasons" => ["completed"]
      },
      "availability" => { "selectable_states" => ["open"] },
      "custom_rules" => []
    },
    "selection_profiles" => { "all" => { "filter" => nil, "priority" => nil } }
  }
end

def issue_number(snapshot, identity)
  issue = snapshot.issues.find { |candidate| candidate.identity == identity }
  issue && issue.ref.display_number
end

def edge_summary(snapshot)
  snapshot.dependencies.map do |edge|
    {
      "origin" => edge.origin,
      "source_display_number" => issue_number(snapshot, edge.source),
      "source_issue" => edge.source.issue,
      "target_display_number" => edge.target && issue_number(snapshot, edge.target),
      "target_issue" => edge.target && edge.target.issue,
      "target_ref" => edge.target_ref
    }
  end
end

def resolver_summary(snapshot, policy)
  outcomes = Dan::Dependency::Resolver.resolve_all(snapshot, policy)
  snapshot.issues.map do |issue|
    outcome = outcomes.fetch(issue.identity)
    {
      "display_number" => issue.ref.display_number,
      "issue" => issue.identity.issue,
      "state" => issue.state.to_s,
      "state_reason" => issue.state_reason,
      "result" => outcome.result.to_s,
      "reasons" => outcome.reasons,
      "blockers" => outcome.blockers.map { |identity| issue_number(snapshot, identity) }
    }
  end
end

def selection_summary(snapshot, strategies)
  result = Dan::Selection::Service.run(
    snapshot: snapshot,
    config: selection_config(strategies),
    max_candidates: 32
  )
  if result.failure
    return {
      "failure" => {
        "reason_code" => result.failure.reason_code.to_s,
        "detail" => result.failure.detail
      },
      "record_digest" => nil,
      "candidates" => nil,
      "evaluations" => nil
    }
  end
  record = result.record
  {
    "failure" => nil,
    "record_digest" => record.digest,
    "candidates" => record.candidates.map { |candidate| candidate.issue.display_number },
    "evaluations" => record.evaluations.map do |evaluation|
      {
        "display_number" => evaluation.issue.display_number,
        "selected" => evaluation.selected,
        "dependency_result" => evaluation.dependency.result.to_s,
        "dependency_reasons" => evaluation.dependency.reasons,
        "blockers" => evaluation.dependency.blockers.map do |identity|
          issue_number(snapshot, identity)
        end,
        "availability_result" => evaluation.availability.result.to_s,
        "availability_reasons" => evaluation.availability.reasons
      }
    end
  }
end

def observe(token, repo, policy, transport)
  source = Dan::Adapters::GitHub::Source.new(
    token: token, repositories: [repo], dependency_policy: policy,
    transport: transport, max_requests: 500, max_retries: 1
  )
  source.observe
end

native = Dan::Policy::DependencyStrategy.new(type: :github_native, section: nil, absent: nil)
markdown = Dan::Policy::DependencyStrategy.new(
  type: :markdown_section, section: "Dependencies", absent: :empty
)
markdown_unknown = Dan::Policy::DependencyStrategy.new(
  type: :markdown_section, section: "Dependencies", absent: :unknown
)

runs = {
  "native_only" => [native],
  "markdown_only" => [markdown],
  "both" => [native, markdown],
  "both_absent_unknown" => [native, markdown_unknown]
}

summaries = {}
all_ok = true

runs.each do |name, strategies|
  policy = dependency_policy(strategies)
  transport = NativeDependencySmoke::RecordingTransport.new(Dan::Adapters::GitHub::Http.new)
  result = observe(token, repo, policy, transport)
  unless result.ok?
    all_ok = false
    summaries[name] = NativeDependencySmoke.failure_summary(
      failure_code: result.failure_code, detail: result.detail,
      token: token, requests: transport.summary
    )
    next
  end
  snapshot = result.value
  if outdir
    path = File.join(outdir, "snapshot-#{name}.json")
    File.write(path, Dan::Schema::CanonicalJson.emit(snapshot.to_h) + "\n")
  end
  selection = selection_summary(snapshot, strategies)
  all_ok = false if NativeDependencySmoke.unexpected_selection_failure?(name, selection)
  schema_valid = Dan::Schema.check_ref("dan.snapshot/v1", snapshot.to_h).empty?
  token_leaked = JSON.generate(snapshot.to_h).include?(token)
  all_ok = false unless NativeDependencySmoke.snapshot_ok?(
    schema_valid: schema_valid, token_leaked: token_leaked
  )
  summaries[name] = NativeDependencySmoke.run_record(
    status: "ok", transport: transport,
    fields: {
      "observed_at" => snapshot.observed_at,
      "scope" => snapshot.scope.map do |repository|
        { "host" => repository.host, "repository" => repository.repository }
      end,
      "complete" => snapshot.complete,
      "coverage" => {
        "issues" => snapshot.coverage.issues.to_s,
        "dependencies" => snapshot.coverage.dependencies.to_s,
        "in_flight" => snapshot.coverage.in_flight.to_s
      },
      "digest" => snapshot.digest,
      "schema_valid" => schema_valid,
      "token_leaked" => token_leaked,
      "issues" => snapshot.issues.map do |issue|
        {
          "display_number" => issue.ref.display_number,
          "issue" => issue.identity.issue,
          "state" => issue.state.to_s,
          "state_reason" => issue.state_reason,
          "proposal_bound" => issue.proposal_bound?,
          "missing_facts" => issue.missing_facts.map(&:to_s)
        }
      end,
      "edges" => edge_summary(snapshot),
      "resolver" => resolver_summary(snapshot, policy),
      "selection" => selection
    }
  )
end

native_summary = summaries["native_only"]
markdown_summary = summaries["markdown_only"]
consistency = {}
if native_summary["status"] == "ok" && markdown_summary["status"] == "ok"
  native_edges = native_summary["edges"]
  markdown_edges = markdown_summary["edges"]
  native_resolved = native_edges.reject { |edge| edge["target_issue"].nil? }
  markdown_resolved = markdown_edges.reject { |edge| edge["target_issue"].nil? }
  consistency = {
    "resolved_edges_equal_ignoring_origin" =>
      NativeDependencySmoke.signatures_equal?(
        native_resolved, markdown_resolved, include_origin: false
      ),
    "all_edges_equal_ignoring_origin" =>
      NativeDependencySmoke.signatures_equal?(
        native_edges, markdown_edges, include_origin: false
      )
  }
  # resolved edge equality is the consistency gate; all_edges is diagnostic
  # because native-only can observe unresolved out-of-scope edges that the
  # markdown absent: empty strategy does not emit.
  all_ok = false unless NativeDependencySmoke.consistency_ok?(consistency)
end

puts JSON.pretty_generate({
  "status" => all_ok ? "ok" : "failed",
  "repo" => repo,
  "runs" => summaries,
  "native_markdown_consistency" => consistency
})
exit(all_ok ? 0 : 1)
