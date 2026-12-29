#!/usr/bin/env ruby
# frozen_string_literal: true

# Release verification for Dan v0.1 (issue #21).
#
# Runs every documented clean-start example against a given CRuby, checks
# retained replay byte identity, and cross-checks the machine-readable
# release evidence pin against the native artifact evidence, target/leg
# artifact manifests, parity log and full-suite logs.
#
# Usage:
#   ruby experiments/release/verify_release.rb [--ruby PATH]
#     [--native-macos DIR] [--native-linux DIR] [--native-run DIR]
#
# When a native bundle directory is supplied, the exact executed binaries
# are hashed and compared with the recorded artifact hashes. Without those
# options the live binary hash check is reported as NOT RUN; recorded
# evidence is still verified. When --native-run DIR is given (the directory
# must match the current host target), the clean-start CLI examples are also
# executed with DIR/dan and their canonical stdout is compared byte-for-byte
# with the CRuby output.

require "digest"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

ROOT = File.expand_path("../..", __dir__)

class VerificationError < StandardError; end

def assert!(condition, message)
  raise VerificationError, message unless condition
end

def assert_equal!(expected, actual, label)
  return if expected == actual

  raise VerificationError, "#{label}: expected #{expected.inspect}, got #{actual.inspect}"
end

def sha256_file(path)
  Digest::SHA256.file(path).hexdigest
end

def read_json(relpath)
  JSON.parse(File.read(File.join(ROOT, relpath)))
end

def run_dan(ruby, *args, expect_success: true)
  stdout, stderr, status = Open3.capture3(ruby, "exe/dan", *args, chdir: ROOT)
  if expect_success && !status.success?
    raise VerificationError,
          "dan #{args.join(' ')} failed with exit #{status.exitstatus}: #{stderr}"
  end
  [stdout, stderr, status]
end

def parse_json(stdout, label)
  JSON.parse(stdout)
rescue JSON::ParserError => e
  raise VerificationError, "#{label}: non-JSON stdout: #{e.message}"
end

def candidates(doc)
  doc.fetch("candidates").map { |candidate| candidate.fetch("issue") }
end

def parse_options(argv)
  options = { ruby: RbConfig.ruby, native_macos: nil, native_linux: nil, native_run: nil }
  until argv.empty?
    arg = argv.shift
    case arg
    when "--ruby"
      options[:ruby] = argv.shift
    when "--native-macos"
      options[:native_macos] = argv.shift
    when "--native-linux"
      options[:native_linux] = argv.shift
    when "--native-run"
      options[:native_run] = argv.shift
    else
      raise VerificationError, "unknown argument: #{arg}"
    end
  end
  options
end

def check_pin_shape(pin)
  assert_equal!("dan.release-evidence/v1", pin.fetch("schema"), "release pin schema")
  assert_equal!("0.1.0", pin.fetch("version"), "release version")
  assert_equal!(21, pin.fetch("issue"), "release issue")
  assert_match = ->(pattern, value, label) do
    assert!(pattern.match?(value.to_s), "#{label}: #{value.inspect} does not match #{pattern.inspect}")
  end
  assert_match.call(/\A[0-9a-f]{40}\z/, pin.fetch("base_commit"), "base_commit")
  %w[packaging_checklist results].each do |key|
    path = pin.dig("release_docs", key)
    assert!(path && File.file?(File.join(ROOT, path)), "missing release doc #{key}: #{path.inspect}")
  end
  gate = pin.fetch("gate_review_state")
  gate_path = File.join(ROOT, gate.fetch("path"))
  assert!(File.file?(gate_path), "missing gate review state #{gate['path']}")
  assert_equal!(gate.fetch("sha256"), sha256_file(gate_path), "gate review state hash")
  gate_doc = JSON.parse(File.read(gate_path))
  assert_equal!("dan.gate-review-state/v1", gate_doc.fetch("schema"), "gate review state schema")
  assert_equal!((2..20).to_a, gate_doc.fetch("mandatory_gate_issues").sort, "mandatory gate issues")
  gate_doc.fetch("entries").each do |entry|
    assert!(entry.fetch("review_state").start_with?("MERGED;"),
            "gate issue #{entry['issue']} review state must be MERGED")
    assert!(entry.fetch("shadow_review_reviews") + entry.fetch("shadow_review_comments") > 0,
            "gate issue #{entry['issue']} has no shadow review record")
  end
  independent = pin.dig("review", "independent_review")
  assert!(independent.fetch("state").include?("COMPLETE"), "independent review must be complete")
  independent.fetch("evidence").each do |relpath|
    path = relpath.split("#", 2).first
    assert!(File.file?(File.join(ROOT, path)), "missing independent review evidence #{relpath}")
  end
end

def check_example_hashes(pin)
  examples = pin.fetch("examples")
  assert_equal!("docs/examples", examples.fetch("root"), "examples root")
  files = examples.fetch("files")
  refute_empty_files!(files)
  files.each do |relpath, expected|
    full = File.join(ROOT, relpath)
    assert!(File.file?(full), "missing example file: #{relpath}")
    assert_equal!(expected, sha256_file(full), "example hash #{relpath}")
  end
  assert!(File.executable?(File.join(ROOT, "docs/examples/custom-rule/rules/design_guard.rb")),
          "custom-rule example must be executable")
end

def refute_empty_files!(files)
  raise VerificationError, "examples.files is empty" if files.empty?
end

def check_evidence_links(pin)
  decisions = pin.fetch("decisions")
  assert_equal!(%w[D-01 D-02 D-03 D-04 D-05 D-06 D-07 D-08 D-09 D-10],
                decisions.map { |entry| entry.fetch("id") }.sort,
                "decision ids")
  criteria = pin.fetch("success_criteria")
  assert_equal!((1..14).map { |n| format("S-%02d", n) },
                criteria.map { |entry| entry.fetch("id") }.sort,
                "success criterion ids")

  entries = decisions + criteria
  entries.each do |entry|
    assert!(!entry.fetch("status").strip.empty?, "#{entry['id']}: empty status")
    assert!(!entry.fetch("summary").strip.empty?, "#{entry['id']}: empty summary")
    evidence = entry.fetch("evidence")
    assert!(evidence.is_a?(Array) && !evidence.empty?, "#{entry['id']}: empty evidence")
    evidence.each do |reference|
      path = reference.split("#", 2).first
      assert!(File.file?(File.join(ROOT, path)), "#{entry['id']}: missing evidence #{reference}")
    end
  end
  d02 = decisions.find { |entry| entry["id"] == "D-02" }
  assert!(d02.fetch("status").include?("OPTIONAL"), "D-02 must remain optional MCP")
  not_run = pin.fetch("not_run")
  assert!(not_run.is_a?(Array) && !not_run.empty?, "not_run must be recorded")
  not_run.each do |entry|
    assert_equal!("NOT RUN", entry.fetch("result"), "not_run status")
    assert!(!entry.fetch("reason").strip.empty?, "not_run reason must be present")
  end
end

def check_toolchain_and_native_evidence(pin)
  toolchain = read_json("toolchain.json")
  historical_path = "docs/pins/toolchain-v0.1.0.json"
  historical = read_json(historical_path)
  native_pin = read_json(pin.dig("native_artifacts", "pin"))
  assert_equal!(sha256_file(File.join(ROOT, pin.dig("native_artifacts", "pin"))),
                pin.dig("native_artifacts", "pin_sha256"),
                "native artifact pin hash in release pin")
  pin.fetch("native_artifacts").fetch("targets").each do |target, artifacts|
    artifacts.each do |name, expected|
      assert_equal!(native_pin.dig("targets", target, "artifacts", name), expected,
                    "release pin artifact #{target}/#{name}")
    end
  end
  assert_equal!("dan.native-artifacts-evidence/v1", native_pin.fetch("schema"), "native pin schema")
  # v0.1.0 release evidence binds the historical toolchain snapshot, not the
  # current development tree whose Ruby support policy advanced after v0.1.0.
  assert_equal!(sha256_file(File.join(ROOT, historical_path)),
                native_pin.dig("toolchain_manifest", "sha256"),
                "historical toolchain hash in native pin")
  assert_equal!(sha256_file(File.join(ROOT, historical_path)),
                pin.dig("toolchain", "sha256"),
                "historical toolchain hash in release pin")
  assert_equal!(historical.dig("spinel", "tag"), toolchain.dig("spinel", "tag"), "spinel tag")
  assert_equal!(historical.dig("spinel", "commit"), toolchain.dig("spinel", "commit"), "spinel commit")
  assert_equal!(historical.dig("spinel", "tag"), pin.dig("toolchain", "spinel", "tag"), "release spinel tag")
  assert_equal!(historical.dig("spinel", "commit"), pin.dig("toolchain", "spinel", "commit"), "release spinel commit")
  assert_equal!(historical.dig("ruby", "compatibility_matrix").map { |entry| entry.fetch("version") },
                pin.dig("toolchain", "compatibility_matrix"), "v0.1.0 ruby matrix")
  assert_includes_str(toolchain.dig("ruby", "compatibility_matrix").map { |entry| entry.fetch("version") }.join(","),
                      "3.4.13", "current toolchain keeps 3.4.13 support")
  assert_includes_str(toolchain.dig("ruby", "compatibility_matrix").map { |entry| entry.fetch("version") }.join(","),
                      "4.0.10", "current toolchain keeps 4.0.10 support")

  native_pin.fetch("targets").each do |target, entry|
    manifest = read_manifest(entry.fetch("artifact_manifest"))
    leg_manifest = read_manifest(entry.fetch("leg_artifact_manifest"))
    assert_equal!(manifest.sort, leg_manifest.sort, "#{target}: target/leg artifact manifests differ")
    entry.fetch("artifacts").each do |name, sha|
      assert_match_sha = ->(label, value) do
        assert!(/\A[0-9a-f]{64}\z/.match?(value.to_s), "#{label}: invalid SHA256 #{value.inspect}")
      end
      assert_match_sha.call("#{target}/#{name}", sha)
      target_line = manifest.find { |l| l.split(/\s+/).last == name || l.split(/\s+/).last.end_with?("/#{name}") }
      assert!(target_line, "#{target}/#{name}: missing from #{entry['artifact_manifest']}")
      assert_equal!(sha, target_line.split(/\s+/).first, "#{target}/#{name}: manifest hash")
      leg_target_line = leg_manifest.find { |l| l.split(/\s+/).last == name || l.split(/\s+/).last.end_with?("/#{name}") }
      assert!(leg_target_line, "#{target}/#{name}: missing from leg manifest")
      assert_equal!(sha, leg_target_line.split(/\s+/).first, "#{target}/#{name}: leg manifest hash")
    end
  end

  legs = native_pin.fetch("legs")
  assert_equal!(%w[cruby3413 cruby40 native-linux-x86_64 native-macos-arm64 oracle],
                legs.map { |leg| leg.fetch("name") }.sort, "native evidence legs")
  legs.each do |leg|
    assert_equal!("PASS", leg.fetch("result"), "leg #{leg['name']}")
    log_path = File.join(ROOT, leg.fetch("log"))
    assert!(File.file?(log_path), "missing leg log #{leg['log']}")
    log = File.read(log_path)
    assert_includes_str(log, "exit=0", "leg log #{leg['name']} does not record PASS exit")
  end

  full_suites = native_pin.fetch("full_suites")
  assert!(!full_suites.empty?, "no recorded full suites")
  full_suites.each do |suite|
    log = File.read(File.join(ROOT, suite.fetch("log")))
    match = log.match(/(\d+) runs, (\d+) assertions, (\d+) failures, (\d+) errors, (\d+) skips/)
    assert!(match, "missing summary in #{suite['log']}")
    assert_equal!(suite.fetch("runs"), match[1].to_i, "#{suite['log']} runs")
    assert_equal!(suite.fetch("assertions"), match[2].to_i, "#{suite['log']} assertions")
    assert_equal!(suite.fetch("failures"), match[3].to_i, "#{suite['log']} failures")
    assert_equal!(suite.fetch("errors"), match[4].to_i, "#{suite['log']} errors")
    assert_equal!(suite.fetch("skips"), match[5].to_i, "#{suite['log']} skips")
    assert_equal!("PASS", suite.fetch("result"), "#{suite['log']} result")
  end

  parity_path = File.join(ROOT, native_pin.dig("parity", "comparison_log"))
  parity_lines = File.readlines(parity_path, chomp: true).reject(&:empty?)
  assert!(parity_lines.none? { |line| line.start_with?("DIFF ") }, "parity log has DIFF lines")
  assert_includes_str(parity_lines.join("\n"),
                      "compared_files=#{native_pin.dig('parity', 'canonical_files_per_leg')}",
                      "parity file count")
  assert_includes_str(File.read(File.join(ROOT, pin.dig("release_docs", "results"))),
                      "NOT RUN", "results doc must retain NOT RUN statuses")
end

def read_manifest(relpath)
  path = File.join(ROOT, relpath)
  assert!(File.file?(path), "missing manifest #{relpath}")
  File.readlines(path, chomp: true).reject(&:empty?)
end

def assert_includes_str(haystack, needle, label)
  raise VerificationError, "#{label}: missing #{needle.inspect}" unless haystack.include?(needle)
end

def check_optional_native_hashes(native_paths, pin)
  native_pin = read_json(pin.dig("native_artifacts", "pin"))
  results = {}
  { "macos-arm64" => native_paths[:macos], "linux-x86_64" => native_paths[:linux] }.each do |target, dir|
    if dir.nil? || dir.empty?
      results[target] = "NOT RUN (no native bundle directory supplied)"
      next
    end
    assert!(File.directory?(dir), "native directory missing: #{dir}")
    artifacts = native_pin.dig("targets", target, "artifacts")
    artifacts.each do |name, expected|
      path = File.join(dir, name)
      assert!(File.file?(path), "native artifact missing: #{path}")
      assert_equal!(expected, sha256_file(path), "live native artifact #{target}/#{name}")
    end
    results[target] = "PASS (#{artifacts.length} artifacts matched)"
  end
  results
end

def check_native_example_parity(ruby, native_bin)
  assert!(File.executable?(native_bin), "native dan executable missing: #{native_bin}")
  commands = [
    ["validate-config", "--config", "docs/examples/selection/config.yaml"],
    ["select", "--snapshot", "docs/examples/selection/backlog.json",
     "--config", "docs/examples/selection/config.yaml", "--profile", "milestone"],
    ["select", "--snapshot", "docs/examples/selection/backlog.json",
     "--config", "docs/examples/selection/config.yaml", "--profile", "bug-fix"],
    ["select", "--snapshot", "docs/examples/selection/backlog.json",
     "--config", "docs/examples/selection/config.yaml", "--profile", "open-ended"],
    ["select", "--snapshot", "docs/examples/selection/backlog.json",
     "--config", "docs/examples/selection/config.yaml", "--profile", "milestone",
     "--filter", "{\"all\":[]}"],
    ["select", "--snapshot", "docs/examples/selection/backlog.json",
     "--config", "docs/examples/selection/config.yaml", "--profile", "open-ended",
     "--filter", "{\"milestone\":\"v0.5\"}"],
    ["explain", "--issue", "acme/widgets#108",
     "--snapshot", "docs/examples/selection/backlog.json",
     "--config", "docs/examples/selection/config.yaml", "--profile", "open-ended"],
    ["explain", "--issue", "acme/widgets#113",
     "--snapshot", "docs/examples/selection/backlog.json",
     "--config", "docs/examples/selection/config.yaml", "--profile", "open-ended"],
    ["validate-config", "--config", "docs/examples/alternate-format/config.yaml"],
    ["select", "--snapshot", "docs/examples/alternate-format/backlog.json",
     "--config", "docs/examples/alternate-format/config.yaml", "--profile", "triage"],
    ["select", "--snapshot", "docs/examples/alternate-format/backlog.json",
     "--config", "docs/examples/alternate-format/config.yaml", "--profile", "changes"],
    ["select", "--snapshot", "docs/examples/alternate-format/backlog.json",
     "--config", "docs/examples/alternate-format/config.yaml", "--profile", "open-ended"],
    ["validate-config", "--config", "docs/examples/custom-rule/config.yaml"],
    ["select", "--snapshot", "docs/examples/custom-rule/backlog.json",
     "--config", "docs/examples/custom-rule/config.yaml", "--profile", "feature"],
    ["select", "--snapshot", "docs/examples/custom-rule/backlog.json",
     "--config", "docs/examples/custom-rule/config.yaml", "--profile", "open-ended"],
    ["explain", "--issue", "acme/widgets#202",
     "--snapshot", "docs/examples/custom-rule/backlog.json",
     "--config", "docs/examples/custom-rule/config.yaml", "--profile", "feature"],
    ["explain", "--issue", "acme/widgets#203",
     "--snapshot", "docs/examples/custom-rule/backlog.json",
     "--config", "docs/examples/custom-rule/config.yaml", "--profile", "open-ended"]
  ]
  commands.each do |args|
    cruby_out, cruby_err, cruby_st = Open3.capture3(ruby, "exe/dan", *args, chdir: ROOT)
    native_out, native_err, native_st = Open3.capture3(native_bin, *args, chdir: ROOT)
    label = "native parity dan #{args.join(' ')}"
    raise VerificationError, "#{label}: CRuby failed: #{cruby_err}" unless cruby_st.success?
    raise VerificationError, "#{label}: native failed: #{native_err}" unless native_st.success?

    assert_equal!(cruby_out, native_out, label)
  end

  [
    ["selection", "docs/examples/selection/backlog.json", "docs/examples/selection/config.yaml", "open-ended", "acme/widgets#108"],
    ["custom", "docs/examples/custom-rule/backlog.json", "docs/examples/custom-rule/config.yaml", "feature", "acme/widgets#202"]
  ].each do |label, snapshot, config, profile, issue|
    Dir.mktmpdir("dan-release-native", "/tmp") do |dir|
      cr_record = File.join(dir, "cr-#{label}.json")
      nat_record = File.join(dir, "nat-#{label}.json")
      common = ["select", "--snapshot", snapshot, "--config", config, "--profile", profile]
      cr_select = Open3.capture3(ruby, "exe/dan", *common, "--sidecar", cr_record, chdir: ROOT)
      nat_select = Open3.capture3(native_bin, *common, "--sidecar", nat_record, chdir: ROOT)
      raise VerificationError, "native #{label} select failed: #{nat_select[1]}" unless nat_select[2].success?
      raise VerificationError, "CRuby #{label} select failed: #{cr_select[1]}" unless cr_select[2].success?

      assert_equal!(cr_select[0], nat_select[0], "native #{label} select bytes")
      cr_replay = Open3.capture3(ruby, "exe/dan", "replay", "--record", cr_record, chdir: ROOT)
      nat_replay_own = Open3.capture3(native_bin, "replay", "--record", nat_record, chdir: ROOT)
      nat_replay_cr = Open3.capture3(native_bin, "replay", "--record", cr_record, chdir: ROOT)
      assert!(nat_replay_own[2].success?, "native #{label} replay own failed: #{nat_replay_own[1]}")
      assert!(nat_replay_cr[2].success?, "native #{label} replay CRuby record failed: #{nat_replay_cr[1]}")
      assert_equal!(cr_select[0], nat_replay_own[0], "native #{label} own replay bytes")
      assert_equal!(cr_select[0], nat_replay_cr[0], "native #{label} CRuby-record replay bytes")
      assert_equal!(cr_select[0], cr_replay[0], "CRuby #{label} replay bytes")
      [cr_record, nat_record].each do |record|
        cr_explain = Open3.capture3(ruby, "exe/dan", "explain", "--issue", issue,
                                    "--record", record, chdir: ROOT)
        nat_explain = Open3.capture3(native_bin, "explain", "--issue", issue,
                                      "--record", record, chdir: ROOT)
        assert!(nat_explain[2].success?, "native #{label} explain record failed: #{nat_explain[1]}")
        assert_equal!(cr_explain[0], nat_explain[0], "native #{label} explain record bytes")
      end
    end
  end
end

def check_design_guard_example(ruby)
  %w[
    docs/examples/custom-rule/rules/design_guard.rb
    docs/examples/custom-rule/test_design_guard.rb
  ].each do |relpath|
    stdout, stderr, status = Open3.capture3(ruby, "-c", relpath, chdir: ROOT)
    assert!(status.success? && stdout.include?("Syntax OK"),
            "#{relpath}: ruby -c failed: #{stderr}")
  end
  stdout, stderr, status = Open3.capture3(
    ruby, "docs/examples/custom-rule/test_design_guard.rb", chdir: ROOT
  )
  assert!(status.success?, "design_guard regression failed: #{stderr}")
  assert_includes_str(stdout, "PASS (9 cases)", "design_guard regression output")
  stdout.strip
end

def check_examples(ruby)
  # 1. Main selection example: profile switching, priority vs Filter, overrides.
  validate = run_dan(ruby, "validate-config", "--config", "docs/examples/selection/config.yaml").first
  assert_equal!(true, parse_json(validate, "validate selection config").fetch("valid"), "valid selection config")

  expected_profiles = {
    "milestone" => %w[I_crit I_feat I_ready_dep],
    "bug-fix" => %w[I_crit I_bug_second I_bug_outside],
    "open-ended" => %w[I_crit I_explicit I_feat I_ready_dep I_bug_outside I_bug_second]
  }
  docs = {}
  expected_profiles.each do |profile, expected|
    doc = parse_json(
      run_dan(ruby, "select",
              "--snapshot", "docs/examples/selection/backlog.json",
              "--config", "docs/examples/selection/config.yaml",
              "--profile", profile).first,
      "select #{profile}"
    )
    assert_equal!(expected, candidates(doc), "profile #{profile} candidates")
    docs[profile] = doc
  end

  open_ended = docs.fetch("open-ended")
  assert_equal!("default", open_ended.dig("policy", "origins", "filter"), "open-ended filter origin")
  assert_equal!("profile", open_ended.dig("policy", "origins", "priority"), "open-ended priority origin")

  widened = parse_json(
    run_dan(ruby, "select",
            "--snapshot", "docs/examples/selection/backlog.json",
            "--config", "docs/examples/selection/config.yaml",
            "--profile", "milestone",
            "--filter", "{\"all\":[]}").first,
    "milestone empty filter override"
  )
  assert_equal!(expected_profiles.fetch("open-ended"), candidates(widened), "empty filter override candidates")
  assert_equal!("invocation", widened.dig("policy", "origins", "filter"), "override filter origin")
  assert_equal!("profile", widened.dig("policy", "origins", "priority"), "override priority origin")

  narrowed = parse_json(
    run_dan(ruby, "select",
            "--snapshot", "docs/examples/selection/backlog.json",
            "--config", "docs/examples/selection/config.yaml",
            "--profile", "open-ended",
            "--filter", "{\"milestone\":\"v0.5\"}").first,
    "open-ended milestone filter override"
  )
  assert_equal!(expected_profiles.fetch("milestone"), candidates(narrowed), "milestone filter override candidates")

  blocked_explain = parse_json(
    run_dan(ruby, "explain", "--issue", "acme/widgets#108",
            "--snapshot", "docs/examples/selection/backlog.json",
            "--config", "docs/examples/selection/config.yaml",
            "--profile", "open-ended").first,
    "explain blocked"
  )
  assert_equal!(false, blocked_explain.fetch("selected"), "I_blocked selected")
  assert_equal!("BLOCKED", blocked_explain.dig("evaluation", "dependency", "result"), "I_blocked dependency")
  assert_includes_str(blocked_explain.dig("evaluation", "dependency", "reasons").join(","),
                      "incomplete_prerequisite", "I_blocked dependency reason")

  excluded_explain = parse_json(
    run_dan(ruby, "explain", "--issue", "acme/widgets#113",
            "--snapshot", "docs/examples/selection/backlog.json",
            "--config", "docs/examples/selection/config.yaml",
            "--profile", "open-ended").first,
    "explain excluded"
  )
  assert_equal!(false, excluded_explain.fetch("selected"), "I_excluded selected")
  assert_equal!("INELIGIBLE", excluded_explain.dig("evaluation", "scope", "result"), "I_excluded scope")
  assert_includes_str(excluded_explain.dig("evaluation", "scope", "reasons").join(","),
                      "standing_exclusion_label", "I_excluded reason")

  Dir.mktmpdir("dan-release-example", "/tmp") do |dir|
    record = File.join(dir, "selection-record.json")
    selected = run_dan(ruby, "select",
                       "--snapshot", "docs/examples/selection/backlog.json",
                       "--config", "docs/examples/selection/config.yaml",
                       "--profile", "open-ended",
                       "--sidecar", record).first
    replayed = run_dan(ruby, "replay", "--record", record).first
    assert_equal!(selected, replayed, "retained replay bytes")
    assert_equal!(open_ended.fetch("digest"), parse_json(replayed, "replay").fetch("digest"), "replay digest")
    from_record = parse_json(
      run_dan(ruby, "explain", "--issue", "acme/widgets#108", "--record", record).first,
      "explain from retained record"
    )
    assert_equal!("record", from_record.fetch("mode"), "explain record mode")
    assert_equal!("BLOCKED", from_record.dig("evaluation", "dependency", "result"), "record dependency")
  end

  # 2. Alternate issue format/label convention example.
  validate_alt = parse_json(
    run_dan(ruby, "validate-config", "--config", "docs/examples/alternate-format/config.yaml").first,
    "validate alternate config"
  )
  assert_equal!(true, validate_alt.fetch("valid"), "valid alternate config")
  alt_expected = {
    "triage" => %w[A_bug],
    "changes" => %w[A_change],
    "open-ended" => %w[A_bug A_change]
  }
  alt_expected.each do |profile, expected|
    doc = parse_json(
      run_dan(ruby, "select",
              "--snapshot", "docs/examples/alternate-format/backlog.json",
              "--config", "docs/examples/alternate-format/config.yaml",
              "--profile", profile).first,
      "alternate #{profile}"
    )
    assert_equal!(expected, candidates(doc), "alternate #{profile} candidates")
  end

  # 3. External custom-rule example (+ replay without rerun).
  validate_custom = parse_json(
    run_dan(ruby, "validate-config", "--config", "docs/examples/custom-rule/config.yaml").first,
    "validate custom-rule config"
  )
  assert_equal!(true, validate_custom.fetch("valid"), "valid custom-rule config")

  custom_feature = parse_json(
    run_dan(ruby, "select",
            "--snapshot", "docs/examples/custom-rule/backlog.json",
            "--config", "docs/examples/custom-rule/config.yaml",
            "--profile", "feature").first,
    "custom feature select"
  )
  assert_equal!(%w[I_design_ok], candidates(custom_feature), "custom feature candidates")

  custom_open = parse_json(
    run_dan(ruby, "select",
            "--snapshot", "docs/examples/custom-rule/backlog.json",
            "--config", "docs/examples/custom-rule/config.yaml",
            "--profile", "open-ended").first,
    "custom open-ended select"
  )
  assert_equal!(%w[I_design_ok I_design_bug], candidates(custom_open), "custom open-ended candidates")

  custom_missing = parse_json(
    run_dan(ruby, "explain", "--issue", "acme/widgets#202",
            "--snapshot", "docs/examples/custom-rule/backlog.json",
            "--config", "docs/examples/custom-rule/config.yaml",
            "--profile", "feature").first,
    "custom explain missing"
  )
  rules = custom_missing.dig("evaluation", "readiness", "rules")
  custom_rule = rules.find { |rule| rule["rule_id"] == "custom/design-approved" }
  assert!(custom_rule, "custom rule outcome missing")
  assert_equal!("FAIL", custom_rule.fetch("result"), "I_design_missing custom result")
  assert_equal!("section_missing", custom_rule.fetch("reason_code"), "I_design_missing custom reason")

  custom_bug = parse_json(
    run_dan(ruby, "explain", "--issue", "acme/widgets#203",
            "--snapshot", "docs/examples/custom-rule/backlog.json",
            "--config", "docs/examples/custom-rule/config.yaml",
            "--profile", "open-ended").first,
    "custom explain bug"
  )
  bug_rule = custom_bug.dig("evaluation", "readiness", "rules")
    .find { |rule| rule["rule_id"] == "custom/design-approved" }
  assert!(bug_rule, "bug custom rule outcome missing")
  assert_equal!("SKIP", bug_rule.fetch("result"), "I_design_bug custom result")
  assert_equal!("not_applicable", bug_rule.fetch("reason_code"), "I_design_bug custom reason")

  Dir.mktmpdir("dan-release-custom", "/tmp") do |dir|
    record = File.join(dir, "custom-record.json")
    selected = run_dan(ruby, "select",
                       "--snapshot", "docs/examples/custom-rule/backlog.json",
                       "--config", "docs/examples/custom-rule/config.yaml",
                       "--profile", "feature",
                       "--sidecar", record).first
    replayed = run_dan(ruby, "replay", "--record", record).first
    assert_equal!(selected, replayed, "custom retained replay bytes")
  end

  docs.fetch("open-ended").fetch("digest")
end

def main
  options = parse_options(ARGV)
  pin = read_json("docs/pins/release-v0.1.0.json")
  check_pin_shape(pin)
  puts "PASS release pin shape (version #{pin.fetch('version')})"
  check_example_hashes(pin)
  puts "PASS example file hashes (#{pin.dig('examples', 'files').length} files)"
  check_evidence_links(pin)
  puts "PASS evidence index links (#{pin.fetch('decisions').length} decisions, #{pin.fetch('success_criteria').length} success criteria)"
  check_toolchain_and_native_evidence(pin)
  puts "PASS toolchain and native artifact evidence (recorded hashes, legs, parity, full suites)"
  native_status = check_optional_native_hashes(
    { macos: options.fetch(:native_macos), linux: options.fetch(:native_linux) }, pin
  )
  native_status.each { |target, status| puts "native #{target}: #{status}" }
  digest = check_examples(options.fetch(:ruby))
  puts "PASS documented clean-start examples (#{options.fetch(:ruby)})"
  puts "PASS " + check_design_guard_example(options.fetch(:ruby))
  puts "PASS retained replay byte identity (selection and custom-rule records)"
  puts "observed open-ended record digest: #{digest}"
  native_run = options.fetch(:native_run)
  if native_run.nil?
    puts "native example parity: NOT RUN (no --native-run directory supplied)"
  else
    check_native_example_parity(options.fetch(:ruby), File.join(native_run, "dan"))
    puts "PASS native artifact clean-start example parity (#{native_run})"
  end
  puts "RESULT: PASS"
rescue VerificationError => e
  warn "FAIL: #{e.message}"
  exit 1
end

main
