#!/usr/bin/env ruby
# frozen_string_literal: true

# Compose machine-readable evidence documents from the artifacts produced by
# the upstream compatibility lane (issue #78). All evidence keeps the exact
# source/compiler/runner/dependency tuple and honest status boundaries.

require "json"
require "time"
require_relative "ledger"

module DanSpinelUpstream
  module Evidence
    module_function

    def read_json(dir, name)
      path = File.join(dir, name)
      return nil unless File.file?(path)

      JSON.parse(File.read(path, encoding: "utf-8"))
    rescue StandardError
      nil
    end

    def verification_state_for(status)
      case status
      when "PASS" then "verified"
      when "FAIL" then "failed"
      when "SKIPPED_CURRENT" then "skipped"
      else "unknown"
      end
    end

    def native(meta_dir:, status:, track:, platform:, run_id:, artifact_name:, started_at:, finished_at:,
               baseline: false, job_status: nil)
      resolution = read_json(meta_dir, "resolution.json")
      tuple = read_json(meta_dir, "tuple.json")
      decision = read_json(meta_dir, "decision.json")
      deps = read_json(meta_dir, "deps.json")
      runner = read_json(meta_dir, "runner.json")
      tooling = read_json(meta_dir, "tooling.json")
      compiler = read_json(meta_dir, "compiler.json")
      checks = read_json(meta_dir, "checks.json") || {}
      classification = read_json(meta_dir, "classification.json")
      spinel = resolution && resolution["spinel"] ? resolution["spinel"] : {}
      dan = resolution && resolution["dan"] ? resolution["dan"] : {}
      doc = {
        "schema" => EVIDENCE_SCHEMA,
        "kind" => baseline ? "pinned-baseline" : "native",
        "baseline" => baseline ? "pinned-source" : nil,
        "track" => track,
        "platform" => platform,
        "status" => status,
        "verification_state" => verification_state_for(status),
        "job_status" => job_status,
        "failure_class" => classification && classification["failure_class"],
        "failure_classification" => classification,
        "failed_phase" => classification && classification["phase"],
        "started_at" => started_at,
        "finished_at" => finished_at,
        "recorded_at" => Time.now.utc.iso8601,
        "run_id" => run_id,
        "artifact_name" => artifact_name,
        "dan" => {
          "repository" => dan["repository"],
          "source" => dan["source"],
          "ref_name" => dan["ref_name"],
          "release_tag" => dan["release_tag"],
          "commit" => dan["commit"],
          "tree_sha" => dan["tree_sha"]
        },
        "spinel" => {
          "repository" => spinel["repository"],
          "kind" => spinel["kind"],
          "ref_name" => spinel["ref_name"],
          "release_tag" => spinel["release_tag"],
          "released_at" => spinel["released_at"],
          "html_url" => spinel["html_url"],
          "commit" => spinel["commit"],
          "tree_sha" => spinel["tree_sha"]
        },
        "compiler" => compiler,
        "dependencies" => deps && deps["dependencies"],
        "dependencies_evidence" => deps,
        "build_host" => runner,
        "ruby_contract" => resolution && resolution["ruby"],
        "timestamps" => {
          "started_at" => started_at,
          "finished_at" => finished_at,
          "resolved_at" => resolution && resolution["resolved_at"],
          "build_started_at" => compiler && compiler["build_started_at"],
          "build_finished_at" => compiler && compiler["build_finished_at"]
        },
        "tooling" => tooling,
        "tuple" => tuple,
        "tuple_key" => decision ? decision["tuple_key"] : (tuple ? Tuple.key(tuple) : nil),
        "decision" => decision,
        "stale" => decision ? decision["stale"] : nil,
        "last_verified" => decision ? decision["last_verified"] : nil,
        "checks" => checks,
        "surfaces" => {
          "optional_mcp_native" => {
            "status" => "NOT RUN",
            "reason" => "Native MCP is outside Dan v0.1 support; verified separately under CRuby only."
          },
          "live_github_observation" => {
            "status" => "NOT RUN",
            "reason" => "Offline deterministic lane: no live service credentials used."
          },
          "taisan_live_launcher_admission" => {
            "status" => "NOT RUN",
            "reason" => "No TAISAN_BIN/live service in this lane; deterministic local contracts are recorded separately."
          }
        }
      }
      doc
    end

    def surface(surface:, mode:, status:, details:, run_id:, started_at:, finished_at:,
                track:, extra: {})
      {
        "schema" => SURFACE_SCHEMA,
        "surface" => surface,
        "mode" => mode,
        "status" => status,
        "details" => details,
        "track" => track,
        "run_id" => run_id,
        "started_at" => started_at,
        "finished_at" => finished_at,
        "recorded_at" => Time.now.utc.iso8601,
        "surfaces" => extra
      }
    end
  end

  def self.main(argv)
    command = argv.shift
    case command
    when "native"
      options = { "baseline" => false }
      until argv.empty?
        arg = argv.shift
        case arg
        when "--meta-dir" then options["meta_dir"] = argv.shift
        when "--out" then options["out"] = argv.shift
        when "--status" then options["status"] = argv.shift
        when "--track" then options["track"] = argv.shift
        when "--platform" then options["platform"] = argv.shift
        when "--run-id" then options["run_id"] = argv.shift
        when "--artifact-name" then options["artifact_name"] = argv.shift
        when "--started-at" then options["started_at"] = argv.shift
        when "--finished-at" then options["finished_at"] = argv.shift
        when "--baseline" then options["baseline"] = argv.shift.to_s == "true"
        when "--job-status" then options["job_status"] = argv.shift
        else warn "evidence.rb native: unknown argument #{arg}"; return 64
        end
      end
      doc = Evidence.native(
        meta_dir: options.fetch("meta_dir"), status: options.fetch("status"),
        track: options.fetch("track"), platform: options.fetch("platform"),
        run_id: options["run_id"].to_s, artifact_name: options["artifact_name"].to_s,
        started_at: options.fetch("started_at"), finished_at: options.fetch("finished_at"),
        baseline: options["baseline"], job_status: options["job_status"]
      )
      write_json(options.fetch("out"), doc)
      puts JSON.generate(doc)
      0
    when "surface"
      options = {}
      until argv.empty?
        arg = argv.shift
        case arg
        when "--surface" then options["surface"] = argv.shift
        when "--mode" then options["mode"] = argv.shift
        when "--status" then options["status"] = argv.shift
        when "--details" then options["details"] = argv.shift
        when "--track" then options["track"] = argv.shift
        when "--run-id" then options["run_id"] = argv.shift
        when "--started-at" then options["started_at"] = argv.shift
        when "--finished-at" then options["finished_at"] = argv.shift
        when "--out" then options["out"] = argv.shift
        else warn "evidence.rb surface: unknown argument #{arg}"; return 64
        end
      end
      doc = Evidence.surface(
        surface: options.fetch("surface"), mode: options.fetch("mode"),
        status: options.fetch("status"), details: options.fetch("details"),
        track: options.fetch("track"), run_id: options["run_id"].to_s,
        started_at: options.fetch("started_at"), finished_at: options.fetch("finished_at")
      )
      write_json(options.fetch("out"), doc)
      puts JSON.generate(doc)
      0
    else
      warn "usage: evidence.rb native|surface ..."
      64
    end
  rescue KeyError => e
    warn "evidence.rb: missing required argument: #{e.message}"
    64
  rescue StandardError => e
    warn "evidence.rb: #{e.class}: #{e.message}"
    1
  end
end

if __FILE__ == $PROGRAM_NAME
  exit DanSpinelUpstream.main(ARGV.dup)
end
