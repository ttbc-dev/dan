#!/usr/bin/env ruby
# frozen_string_literal: true

# Failure classification for the Spinel upstream compatibility lane
# (issue #78). Separates upstream compiler/runtime/dependency regressions
# from Dan/tooling defects and runner/capacity/network/timeout problems.

require "json"
require "time"

module DanSpinelUpstream
  CLASSIFY_SCHEMA = "dan.spinel-upstream-failure/v1"
  NETWORK_PATTERN = /could not resolve host|couldn't resolve host|connection timed out|operation timed out|timeout was reached|connection refused|failed to connect|cannot connect|connection reset|reset by peer|tls handshake|ssl connect error|ssl handshake|gnutls_handshake|network is unreachable|network unreachable|no route to host|temporary failure in name resolution|unable to access|could not read from remote repository|failed to connect to|fetch failed|early eof|fatal: unable to access|curl: \([0-9]+\)|curl error|proxy|rate limit|secondary rate|too many requests|\b50[234]\b/i
  TIMEOUT_PATTERN = /timeout after|timed out|exit code 124|operation was canceled/i
  RUNNER_PATTERN = /runner architecture mismatch|no space left on device|killed|out of memory|\boom\b|library not loaded|cannot open shared object file|unapproved dynamic library|missing native artifacts/i
  COMPILE_PATTERN = /COMPILE-FAIL|refus|unsupported syntax|segmentation fault|illegal instruction/i
  SPINEL_BUILD_PATTERN = /make.*\berror\b|fatal error:|undefined reference|collect2: error|no rule to make target/i

  module Classification
    module_function

    def classify(phase:, exit_code: 0, timed_out: false, signals: {}, log_text: "")
      normalized_signals = signals.each_with_object({}) { |(key, value), result| result[key.to_s] = value }
      phase_name = phase.to_s
      text = log_text.to_s
      network = truthy?(normalized_signals["network"]) || text.match?(NETWORK_PATTERN)
      timeout = timed_out || truthy?(normalized_signals["timeout"]) ||
                text.match?(TIMEOUT_PATTERN) || exit_code.to_i == 124
      runner = truthy?(normalized_signals["runner_arch_mismatch"]) ||
               truthy?(normalized_signals["runner_capacity"]) ||
               truthy?(normalized_signals["host_dependency"]) ||
               text.match?(RUNNER_PATTERN)
      compile = truthy?(normalized_signals["compile_fail"]) || text.match?(COMPILE_PATTERN)
      spinel_build = text.match?(SPINEL_BUILD_PATTERN) || truthy?(normalized_signals["spinel_build_failed"])

      failure_class, category, summary, retryable, guidance =
        if phase_name == "invalid_input" || truthy?(normalized_signals["invalid_input"])
          [
            "invalid_input", "setup", "Workflow input or requested ref was rejected before discovery",
            false, "Correct the dispatch inputs; no upstream or pin fallback was attempted."
          ]
        elsif phase_name == "discovery" || phase_name == "resolve_upstream"
          [
            "infrastructure_discovery", "runner",
            "Upstream/Dan revision discovery failed before any build",
            true, "Retry the resolution; verify GitHub API access and ref existence. No pinned fallback is used."
          ]
        elsif timeout || network || runner
          [
            "runner_capacity_network_timeout", "runner",
            "Runner, network, capacity, timeout or host-dependency problem",
            true, "Inspect the sanitized log; retry on a fresh hosted runner. This is not a compiler regression unless the pinned baseline also fails."
          ]
        elsif phase_name == "spinel_build" || phase_name == "spinel_fetch_deps" ||
              phase_name == "spinel_build_deps" || spinel_build
          [
            "upstream_compiler_dependency_regression", "upstream_compiler",
            "Spinel source fetch/dependency/compiler build failure",
            false, "Confirm with the pinned baseline; bisect matz/spinel and prepare a minimal compiler/build repro."
          ]
        elsif phase_name == "native_run" || phase_name == "native_quickstart" ||
              truthy?(normalized_signals["native_failure"])
          [
            "runtime_regression", "upstream_runtime",
            "Compiled native artifact failed a deterministic contract scenario",
            false, "Confirm the same fixture on the pinned baseline; attach the canonical diff/log and minimal repro."
          ]
        elsif phase_name == "compile_artifacts" || compile
          [
            "compiler_regression", "upstream_compiler",
            "Spinel failed to compile Dan sources or native artifacts",
            false, "Confirm with the pinned baseline; bisect the Spinel revision and record the first COMPILE-FAIL source/log."
          ]
        elsif phase_name == "parity_compare" || truthy?(normalized_signals["parity_diff"])
          [
            "dan_or_tooling_defect", "dan_tooling",
            "CRuby/native canonical parity comparison failed",
            false, "Inspect DIFF records; determine whether the fixture, Dan source or harness is wrong before blaming Spinel."
          ]
        elsif %w[mcp taisan evidence workflow cruby_run].include?(phase_name) ||
              truthy?(normalized_signals["test_failure"]) || truthy?(normalized_signals["tooling_failure"])
          [
            "dan_or_tooling_defect", "dan_tooling",
            "Dan source, fixture, MCP/Taisan surface or verification tooling failed",
            false, "Fix the Dan/tooling defect or fixture; do not relax tests. Confirm against the pinned baseline."
          ]
        else
          [
            "unclassified", "unknown",
            "Failure did not match a deterministic classification rule",
            false, "Review the sanitized log and classify manually; do not auto-report upstream or modify pins."
          ]
        end

      {
        "schema" => CLASSIFY_SCHEMA,
        "phase" => phase_name,
        "exit_code" => exit_code.to_i,
        "signals" => normalized_signals,
        "failure_class" => failure_class,
        "category" => category,
        "summary" => summary,
        "retryable" => retryable ? true : false,
        "guidance" => guidance,
        "offline_pinned_baseline_required" => %w[
          upstream_compiler_dependency_regression compiler_regression runtime_regression
          dan_or_tooling_defect unclassified
        ].include?(failure_class),
        "classified_at" => Time.now.utc.iso8601
      }
    end

    def truthy?(value)
      value == true || value.to_s == "true" || value.to_s == "1"
    end
  end

  def self.main(argv)
    options = { phase: "workflow", exit_code: 0, timed_out: false, signals: {}, logs: [], out: nil }
    until argv.empty?
      arg = argv.shift
      case arg
      when "--phase" then options[:phase] = argv.shift.to_s
      when "--exit-code" then options[:exit_code] = argv.shift.to_i
      when "--timed-out" then options[:timed_out] = true
      when "--signal"
        key, value = argv.shift.to_s.split("=", 2)
        options[:signals][key] = value.nil? ? true : value
      when "--log" then options[:logs] << argv.shift
      when "--out" then options[:out] = argv.shift
      else
        warn "classify.rb: unknown argument #{arg}"
        return 64
      end
    end
    log_text = options[:logs].map do |path|
      next "" unless File.file?(path) && File.size(path) <= 1024 * 1024

      File.read(path, encoding: "UTF-8", invalid: :replace, undef: :replace)
    end.join("\n")
    doc = Classification.classify(
      phase: options[:phase], exit_code: options[:exit_code],
      timed_out: options[:timed_out], signals: options[:signals], log_text: log_text
    )
    if options[:out]
      File.write(options[:out], JSON.pretty_generate(doc) + "\n")
    end
    puts JSON.generate(doc)
    0
  rescue StandardError => e
    warn "classify.rb: #{e.class}: #{e.message}"
    1
  end
end

if __FILE__ == $PROGRAM_NAME
  exit DanSpinelUpstream.main(ARGV.dup)
end
