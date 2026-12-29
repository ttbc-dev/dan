#!/usr/bin/env ruby
# frozen_string_literal: true

# Render the upstream compatibility report (job summary + artifact) from
# sanitized evidence documents. Distinguishes PASS, FAIL, SKIPPED_CURRENT,
# STALE prior evidence and NOT RUN surfaces explicitly.

require "json"
require "time"
require_relative "ledger"

module DanSpinelUpstream
  module Report
    module_function

    def read_documents(dir)
      return [] if dir.nil? || dir.empty? || !Dir.exist?(dir)

      docs = []
      Dir.glob(File.join(dir, "**", "*.json")).sort.each do |path|
        next if File.size(path) > 5 * 1024 * 1024

        doc = JSON.parse(File.read(path, encoding: "utf-8"))
        docs << doc if doc.is_a?(Hash)
      rescue StandardError
        next
      end
      docs
    end

    def parse_time(value)
      return nil if value.to_s.empty?

      Time.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end

    def format_time(value)
      time = parse_time(value)
      time ? time.utc.iso8601 : "n/a"
    end

    def escape_cell(value)
      value.to_s.gsub("|", "\\|").gsub("\n", " ")
    end

    def state_for(entry)
      case entry["status"]
      when "PASS"
        entry["decision"].to_h["prior_state"] == "stale" ? "PASS (stale prior re-verified)" : "PASS"
      when "SKIPPED_CURRENT"
        "SKIPPED_CURRENT (not a new PASS)"
      when "FAIL"
        "FAIL"
      else
        entry["status"].to_s
      end
    end

    def render(evidence_docs:, resolution: nil, prior_entries: [], generated_at: Time.now.utc)
      evid = evidence_docs.select { |doc| doc["schema"] == EVIDENCE_SCHEMA }
      surfaces = evidence_docs.select { |doc| doc["schema"] == SURFACE_SCHEMA }
      combined = evid + prior_entries
      lines = []
      lines << "# Spinel upstream compatibility report"
      lines << ""
      lines << "Generated: `#{generated_at.utc.iso8601}`"
      lines << ""
      lines << "> Advisory maintenance signal only. The committed pin in `toolchain.json` remains authoritative,"
      lines << "> and no continuous compatibility guarantee is claimed during unverified gaps. This lane never"
      lines << "> merges, tags, publishes, comments upstream or modifies pins."
      lines << ""

      lines << "## Resolution"
      lines << ""
      if resolution.nil?
        lines << "- Resolution artifact: **NOT AVAILABLE**"
      elsif resolution["status"] != "resolved"
        lines << "- Resolution status: **FAILED** (`#{resolution['failure_class']}`)"
        lines << "- Error: `#{escape_cell(resolution['error'])}`"
        lines << "- Fallback to committed pin: `#{resolution['fallback_to_pinned'] ? 'YES (unsafe)' : 'NO'}`"
      else
        spinel = resolution.fetch("spinel")
        dan = resolution.fetch("dan")
        lines << "- Track: `#{resolution['track']}`"
        lines << "- Upstream: `#{spinel['kind']}` `#{spinel['ref_name']}` -> `#{spinel['commit']}` (tree `#{spinel['tree_sha']}`)"
        lines << "- Dan source: `#{dan['source']}` `#{dan['ref_name']}` -> `#{dan['commit']}` (tree `#{dan['tree_sha']}`)"
        lines << "- Resolved at: `#{format_time(resolution['resolved_at'])}`"
      end
      lines << ""

      lines << "## Verification legs and states"
      lines << ""
      if evid.empty?
        lines << "No verification evidence was recorded for this run."
      else
        lines << "| Track | Platform | Upstream | Dan commit | State | Failure class | Prior state | Stale | Last verified | Tuple key | Run |"
        lines << "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
        evid.sort_by { |doc| [doc["track"].to_s, doc["platform"].to_s] }.each do |doc|
          upstream = doc.dig("spinel", "ref_name").to_s
          upstream = "n/a" if upstream.empty?
          sha = doc.dig("spinel", "commit").to_s
          upstream_label = sha.empty? ? upstream : "#{upstream}@#{sha[0, 12]}"
          state = state_for(doc)
          prior = doc.dig("decision", "prior_state").to_s
          stale = doc.dig("decision", "stale") == true ? "yes" : "no"
          last = doc.dig("decision", "last_verified")
          last_label = if last && last["at"]
                         "#{format_time(last['at'])} @ #{last['upstream_sha'].to_s[0, 12]}"
                       elsif doc["status"] == "PASS"
                         "#{format_time(doc['finished_at'])} @ #{sha[0, 12]}"
                       else
                         "n/a"
                       end
          lines << "| #{escape_cell(doc['track'] || 'n/a')} | #{escape_cell(doc['platform'] || 'n/a')} | " \
                   "#{escape_cell(upstream_label)} | #{escape_cell(doc.dig('dan', 'commit').to_s[0, 12])} | " \
                   "#{escape_cell(state)} | #{escape_cell(doc['failure_class'] || 'n/a')} | " \
                   "#{escape_cell(prior)} | #{stale} | #{escape_cell(last_label)} | " \
                   "#{escape_cell(doc['tuple_key'].to_s[0, 12])} | #{escape_cell(doc['run_id'] || 'n/a')} |"
        end
        lines << ""
        lines << "States: `PASS` is a new verified result; `SKIPPED_CURRENT` records fresh exact-tuple"
        lines << "evidence and is not presented as a new PASS; `FAIL` carries the failure classification;"
        lines << "`Prior state=stale` shows that the previous evidence was older than the freshness bound"
        lines << "(`max_age_days`)."
      end
      lines << ""

      lines << "## Separate verification surfaces"
      lines << ""
      if surfaces.empty?
        lines << "No separate surface evidence was recorded."
      else
        lines << "| Surface | Mode | Status | Failure class | Details |"
        lines << "| --- | --- | --- | --- | --- |"
        surfaces.sort_by { |doc| [doc["surface"].to_s, doc["mode"].to_s] }.each do |doc|
          lines << "| #{escape_cell(doc['surface'])} | #{escape_cell(doc['mode'])} | " \
                   "#{escape_cell(doc['status'])} | #{escape_cell(doc['failure_class'] || 'n/a')} | " \
                   "#{escape_cell(doc['details'])} |"
        end
      end
      lines << ""

      lines << "## Last known verified upstream revisions"
      lines << ""
      passes = combined.select do |doc|
        doc["schema"] == EVIDENCE_SCHEMA && doc["status"] == "PASS" &&
          doc["verification_state"] == "verified"
      end
      if passes.empty?
        lines << "- Upstream master: **NOT YET VERIFIED IN THIS LANE**"
        lines << "- Upstream stable release: **NOT YET VERIFIED IN THIS LANE**"
      else
        %w[master stable].each do |track|
          entries = passes.select { |doc| doc["track"] == track }
                          .sort_by { |doc| parse_time(doc["finished_at"] || doc["recorded_at"]) || Time.at(0).utc }
          latest = entries.last
          if latest.nil?
            lines << "- Upstream #{track}: **NOT YET VERIFIED IN THIS LANE**"
          else
            lines << "- Upstream #{track}: `#{latest.dig('spinel', 'ref_name')}` @ `#{latest.dig('spinel', 'commit')}` " \
                     "against Dan `#{latest.dig('dan', 'commit')}` on `#{latest['platform']}` at " \
                     "`#{format_time(latest['finished_at'] || latest['recorded_at'])}`"
          end
        end
      end
      lines << "- Committed known-good baseline (authoritative): read `toolchain.json` `spinel.tag` / `spinel.commit`."
      lines << ""

      lines << "## Explicit NOT RUN / boundary notes"
      lines << ""
      lines << "- Optional native MCP artifact: **NOT RUN** by default (Dan v0.1 record). The MCP surface is verified"
      lines << "  separately under CRuby against Dan's committed `ruby-mcp` pin; its result is never used as native proof."
      lines << "- Live Taisan launcher/admission integration: **NOT RUN** in this lane (no `TAISAN_BIN`, no live service)."
      lines << "  Deterministic local wire/selection contracts are exercised and recorded separately."
      lines << "- Live GitHub observation: **NOT RUN** in the offline deterministic lane (no live service credentials)."
      lines << "- Any target or surface without recorded evidence is NOT RUN, never PASS."
      lines << ""
      lines.join("\n")
    end
  end

  def self.main(argv)
    options = { evidence_dir: nil, resolution: nil, ledger_dir: nil, out: nil, github_summary: nil, generated_at: nil }
    until argv.empty?
      arg = argv.shift
      case arg
      when "--evidence-dir" then options[:evidence_dir] = argv.shift
      when "--resolution" then options[:resolution] = argv.shift
      when "--ledger-dir" then options[:ledger_dir] = argv.shift
      when "--out" then options[:out] = argv.shift
      when "--github-summary" then options[:github_summary] = argv.shift
      when "--generated-at" then options[:generated_at] = argv.shift
      else
        warn "summarize.rb: unknown argument #{arg}"
        return 64
      end
    end
    docs = Report.read_documents(options[:evidence_dir])
    resolution = if options[:resolution] && File.file?(options[:resolution])
                   JSON.parse(File.read(options[:resolution]))
                 end
    prior_entries = Ledger.load_entries(options[:ledger_dir])
    generated_at = options[:generated_at] ? Time.iso8601(options[:generated_at]) : Time.now.utc
    markdown = Report.render(
      evidence_docs: docs, resolution: resolution,
      prior_entries: prior_entries, generated_at: generated_at
    )
    File.write(options[:out], markdown + "\n") if options[:out]
    if options[:github_summary]
      File.open(options[:github_summary], "a", encoding: "utf-8") { |file| file.write(markdown + "\n") }
    end
    puts markdown
    0
  rescue StandardError => e
    warn "summarize.rb: #{e.class}: #{e.message}"
    1
  end
end

if __FILE__ == $PROGRAM_NAME
  exit DanSpinelUpstream.main(ARGV.dup)
end
