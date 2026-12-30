#!/usr/bin/env ruby
# frozen_string_literal: true

# Canonical tuple keys and stable-release dedupe decisions for the Spinel
# upstream compatibility lane (issue #78). Evidence documents are untrusted
# inputs: malformed or oversized files are ignored, and a skipped check is
# never treated as fresh PASS evidence.

require "digest"
require "json"
require "time"

module DanSpinelUpstream
  TUPLE_SCHEMA = "dan.spinel-upstream-tuple/v1"
  DECISION_SCHEMA = "dan.spinel-upstream-dedupe/v1"
  EVIDENCE_SCHEMA = "dan.spinel-upstream-evidence/v1"
  SURFACE_SCHEMA = "dan.spinel-upstream-surface/v1"
  TOOLING_SCHEMA = "dan.spinel-upstream-tooling/v1"
  MAX_EVIDENCE_BYTES = 5 * 1024 * 1024

  module Canonical
    module_function

    def normalize(value)
      case value
      when Hash
        value.keys.map(&:to_s).sort.each_with_object({}) do |key, result|
          original = value.key?(key) ? key : value.keys.find { |k| k.to_s == key }
          result[key] = normalize(value[original])
        end
      when Array
        value.map { |item| normalize(item) }
      when Symbol
        value.to_s
      else
        value
      end
    end

    def json(value)
      JSON.generate(normalize(value))
    end

    def sha256_text(text)
      Digest::SHA256.hexdigest(text)
    end
  end

  module Tuple
    module_function

    def build(resolution:, platform:, deps:, runner:, toolchain:, tooling:)
      spinel = resolution.fetch("spinel")
      dan = resolution.fetch("dan")
      ruby = toolchain.fetch("ruby")
      {
        "schema" => TUPLE_SCHEMA,
        "track" => resolution.fetch("track"),
        "spinel_source" => {
          "commit" => spinel.fetch("commit"),
          "tree_sha" => spinel.fetch("tree_sha"),
          "kind" => spinel.fetch("kind"),
          "release_tag" => spinel["release_tag"]
        },
        "dan_source" => {
          "commit" => dan.fetch("commit"),
          "tree_sha" => dan.fetch("tree_sha")
        },
        "platform" => platform,
        "runner" => {
          "label" => runner["runner_label"].to_s,
          "system" => runner["system"].to_s,
          "machine" => runner["machine"].to_s
        },
        "c_compiler" => runner["c_compiler"].to_s,
        "build_ruby" => runner["ruby_version"].to_s,
        "oracle_ruby" => {
          "version" => ruby.dig("oracle", "version").to_s,
          "flags" => Array(ruby.dig("oracle", "flags")).map(&:to_s)
        },
        "cruby_matrix" => ruby.fetch("compatibility_matrix").map { |entry| entry.fetch("version").to_s }.sort,
        "dependencies" => deps.fetch("dependencies"),
        "tooling" => {
          "commit" => tooling["commit"].to_s,
          "tree_sha" => tooling["tree_sha"].to_s,
          "workflow_sha256" => tooling["workflow_sha256"].to_s,
          "harness_sha256" => tooling["harness_sha256"].to_s
        }
      }
    end

    def key(tuple)
      Canonical.sha256_text(Canonical.json(tuple))
    end
  end

  module Ledger
    module_function

    STATUS_STATES = {
      "PASS" => "verified",
      "FAIL" => "failed",
      "SKIPPED_CURRENT" => "skipped"
    }.freeze
    MAX_FUTURE_SKEW_SECONDS = 300

    def valid_entry?(entry, now:)
      return false unless entry.is_a?(Hash)
      return false unless entry["schema"] == EVIDENCE_SCHEMA
      status = entry["status"].to_s
      expected_state = STATUS_STATES[status]
      return false unless expected_state && entry["verification_state"] == expected_state
      tuple = entry["tuple"]
      return false unless tuple.is_a?(Hash) && tuple["schema"] == TUPLE_SCHEMA
      key = entry["tuple_key"]
      return false unless key.is_a?(String) && key.match?(/\A[0-9a-f]{64}\z/)
      begin
        return false unless Tuple.key(tuple) == key
      rescue StandardError
        return false
      end
      return false unless entry["track"].is_a?(String) && !entry["track"].empty?
      return false unless entry["platform"].is_a?(String) && !entry["platform"].empty?
      spinel = entry["spinel"]
      dan = entry["dan"]
      return false unless spinel.is_a?(Hash) && dan.is_a?(Hash)
      return false unless spinel["commit"].is_a?(String) && spinel["commit"].match?(/\A[0-9a-f]{40}\z/)
      return false unless dan["commit"].is_a?(String) && dan["commit"].match?(/\A[0-9a-f]{40}\z/)
      return false unless entry["run_id"].nil? || entry["run_id"].is_a?(String)
      return false unless entry["artifact_name"].nil? || entry["artifact_name"].is_a?(String)
      time = parse_time(entry["finished_at"]) || parse_time(entry["recorded_at"])
      return false unless time
      return false if time > now + MAX_FUTURE_SKEW_SECONDS
      true
    end

    def load_entries(dir, now: Time.now.utc)
      return [] if dir.nil? || dir.empty? || !Dir.exist?(dir)

      entries = []
      Dir.glob(File.join(dir, "**", "*.json")).sort.each do |path|
        begin
          next if File.size(path) > MAX_EVIDENCE_BYTES

          doc = JSON.parse(File.read(path, encoding: "utf-8"))
        rescue StandardError
          next
        end
        next unless valid_entry?(doc, now: now)

        entries << doc
      end
      entries
    end

    def parse_time(value)
      return nil if value.nil? || value.to_s.empty?

      Time.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end

    def entry_time(entry)
      parse_time(entry["finished_at"]) || parse_time(entry["recorded_at"]) || Time.at(0).utc
    end

    def last_verified_view(entry)
      return nil unless entry

      {
        "at" => entry["finished_at"] || entry["recorded_at"],
        "upstream_sha" => entry.dig("spinel", "commit"),
        "upstream_ref" => entry.dig("spinel", "ref_name"),
        "upstream_tree_sha" => entry.dig("spinel", "tree_sha"),
        "dan_commit" => entry.dig("dan", "commit"),
        "platform" => entry["platform"],
        "run_id" => entry["run_id"],
        "artifact" => entry["artifact_name"]
      }
    end

    def decide(tuple:, entries:, now:, max_age_days: 14, force: false, ledger_status: "ok")
      key = Tuple.key(tuple)
      entries = Array(entries).select { |entry| valid_entry?(entry, now: now) }
      matching = entries.select { |entry| entry["tuple_key"] == key }
                        .sort_by { |entry| entry_time(entry) }
      latest_pass = matching.reverse.find do |entry|
        entry["status"] == "PASS" && entry["verification_state"] == "verified"
      end
      latest_fail = matching.reverse.find { |entry| entry["status"] == "FAIL" }
      latest_skip = matching.reverse.find { |entry| entry["status"] == "SKIPPED_CURRENT" }

      prior_state = if latest_fail && (!latest_pass || entry_time(latest_fail) >= entry_time(latest_pass))
                      "failed"
                    elsif latest_pass
                      age_days = (now - entry_time(latest_pass)) / 86_400.0
                      age_days <= max_age_days ? "current" : "stale"
                    elsif latest_skip
                      "skipped_only"
                    else
                      "none"
                    end

      ledger_degraded = %w[unavailable partial].include?(ledger_status)
      decision = if force
                   "run"
                 elsif ledger_degraded
                   "run"
                 elsif prior_state == "current"
                   "skip_current"
                 else
                   "run"
                 end
      reason = if force
                 "forced"
               elsif ledger_degraded
                 ledger_status == "partial" ? "ledger_partial" : "ledger_unavailable"
               elsif decision == "skip_current"
                 "fresh_exact_tuple_evidence"
               else
                 {
                   "failed" => "prior_verification_failed",
                   "stale" => "evidence_stale",
                   "skipped_only" => "no_verified_evidence_only_skipped",
                   "none" => "no_prior_evidence"
                 }.fetch(prior_state)
               end

      stale = prior_state == "stale"
      {
        "schema" => DECISION_SCHEMA,
        "track" => tuple.fetch("track"),
        "tuple_key" => key,
        "tuple" => tuple,
        "decision" => decision,
        "reason" => reason,
        "prior_state" => prior_state,
        "stale" => stale,
        "forced" => force ? true : false,
        "max_age_days" => max_age_days,
        "ledger_status" => ledger_status,
        "checked_at" => now.utc.iso8601,
        "last_verified" => last_verified_view(latest_pass),
        "recent_failure" => if latest_fail
                              {
                                "at" => latest_fail["finished_at"] || latest_fail["recorded_at"],
                                "failure_class" => latest_fail["failure_class"],
                                "phase" => latest_fail["failed_phase"]
                              }
                            end
      }
    end
  end

  module ToolingIdentity
    module_function

    def sha256_file(path)
      Digest::SHA256.file(path).hexdigest
    end

    def build(repo:, resolution_path: nil)
      commit = `git -C #{repo.inspect} rev-parse HEAD 2>/dev/null`.strip
      tree = `git -C #{repo.inspect} rev-parse HEAD^{tree} 2>/dev/null`.strip
      raise "cannot read tooling git HEAD/tree in #{repo}" unless commit.match?(/\A[0-9a-f]{40}\z/) && tree.match?(/\A[0-9a-f]{40}\z/)

      workflow_rel = ".github/workflows/spinel-upstream.yml"
      workflow_abs = File.join(repo, workflow_rel)
      workflow_sha = File.file?(workflow_abs) ? sha256_file(workflow_abs) : ""
      files = []
      %w[experiments/spinel-upstream experiments/native-artifacts].each do |rel|
        root = File.join(repo, rel)
        next unless Dir.exist?(root)

        Dir.glob(File.join(root, "**", "*")).sort.each do |path|
          next unless File.file?(path)

          files << [path.sub(/\A#{Regexp.escape(repo)}\/?/, ""), sha256_file(path)]
        end
      end
      %w[toolchain.json docs/pins/ruby-mcp.json].each do |rel|
        path = File.join(repo, rel)
        files << [rel, sha256_file(path)] if File.file?(path)
      end
      harness_lines = files.map { |rel, sha| "#{sha}  #{rel}" }
      doc = {
        "schema" => TOOLING_SCHEMA,
        "commit" => commit,
        "tree_sha" => tree,
        "workflow_sha256" => workflow_sha,
        "harness_manifest" => harness_lines,
        "harness_sha256" => Digest::SHA256.hexdigest(harness_lines.sort.join("\n") + "\n"),
        "resolution_sha256" => resolution_path && File.file?(resolution_path) ? sha256_file(resolution_path) : nil
      }
      doc
    end
  end

  def self.write_json(path, doc)
    File.write(path, JSON.pretty_generate(doc) + "\n")
  end

  def self.main(argv)
    command = argv.shift
    case command
    when "build-tuple"
      options = {}
      until argv.empty?
        arg = argv.shift
        case arg
        when "--resolution" then options[:resolution] = argv.shift
        when "--platform" then options[:platform] = argv.shift
        when "--deps" then options[:deps] = argv.shift
        when "--runner" then options[:runner] = argv.shift
        when "--toolchain" then options[:toolchain] = argv.shift
        when "--tooling" then options[:tooling] = argv.shift
        when "--out" then options[:out] = argv.shift
        else warn "build-tuple: unknown argument #{arg}"; return 64
        end
      end
      tuple = Tuple.build(
        resolution: JSON.parse(File.read(options.fetch(:resolution))),
        platform: options.fetch(:platform),
        deps: JSON.parse(File.read(options.fetch(:deps))),
        runner: JSON.parse(File.read(options.fetch(:runner))),
        toolchain: JSON.parse(File.read(options.fetch(:toolchain))),
        tooling: JSON.parse(File.read(options.fetch(:tooling)))
      )
      write_json(options.fetch(:out), tuple)
      puts Tuple.key(tuple)
      0
    when "decide"
      options = { "max_age_days" => 14, "force" => false, "ledger_status" => "ok" }
      until argv.empty?
        arg = argv.shift
        case arg
        when "--tuple" then options["tuple"] = argv.shift
        when "--ledger-dir" then options["ledger_dir"] = argv.shift
        when "--max-age-days" then options["max_age_days"] = Float(argv.shift)
        when "--force" then options["force"] = argv.shift.to_s == "true"
        when "--ledger-status" then options["ledger_status"] = argv.shift.to_s
        when "--now" then options["now"] = Time.iso8601(argv.shift)
        when "--out" then options["out"] = argv.shift
        when "--outputs" then options["outputs"] = argv.shift
        else warn "decide: unknown argument #{arg}"; return 64
        end
      end
      tuple = JSON.parse(File.read(options.fetch("tuple")))
      now = options["now"] || Time.now.utc
      entries = Ledger.load_entries(options["ledger_dir"], now: now)
      decision = Ledger.decide(
        tuple: tuple, entries: entries, now: now,
        max_age_days: options["max_age_days"], force: options["force"],
        ledger_status: options["ledger_status"]
      )
      write_json(options["out"], decision) if options["out"]
      if options["outputs"]
        File.open(options["outputs"], "a", encoding: "utf-8") do |file|
          {
            "decision" => decision["decision"],
            "dedupe_reason" => decision["reason"],
            "prior_state" => decision["prior_state"],
            "tuple_key" => decision["tuple_key"],
            "stale" => decision["stale"].to_s
          }.each { |key, value| file.puts("#{key}=#{value}") }
        end
      end
      puts JSON.generate(decision)
      0
    when "tooling-identity"
      options = {}
      until argv.empty?
        arg = argv.shift
        case arg
        when "--repo" then options[:repo] = argv.shift
        when "--resolution" then options[:resolution] = argv.shift
        when "--out" then options[:out] = argv.shift
        else warn "tooling-identity: unknown argument #{arg}"; return 64
        end
      end
      doc = ToolingIdentity.build(repo: options.fetch(:repo), resolution_path: options[:resolution])
      write_json(options.fetch(:out), doc)
      puts JSON.generate(doc)
      0
    else
      warn "usage: ledger.rb build-tuple|decide|tooling-identity ..."
      64
    end
  rescue KeyError => e
    warn "ledger.rb: missing argument or input: #{e.message}"
    64
  rescue StandardError => e
    warn "ledger.rb: #{e.class}: #{e.message}"
    1
  end
end

if __FILE__ == $PROGRAM_NAME
  exit DanSpinelUpstream.main(ARGV.dup)
end
