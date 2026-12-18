# frozen_string_literal: true

# Probe: explicit-argv spawn with a cleared-environment allowlist
# (technical-spec §7.1 — custom rules run as external processes; no shell,
# no inherited secrets). Asserts:
#   - argv metacharacters reach the child literally (no shell)
#   - unsetenv_others drops every inherited variable
#   - a marker secret in the parent env never reaches the child
#   - exit status is observable

require "json"
require "shellwords"
require "tmpdir"

$results = []

def check(id, pass, detail)
  $results << pass
  puts "check #{id}: #{pass ? "PASS" : "FAIL"} — #{detail}"
end

def try(&blk)
  blk.call
rescue StandardError => e
  [:error, e.class.to_s]
end

tool = ENV["DAN_RULE_ARGV"]
if tool.nil?
  puts "check spawn_env: NOT RUN — DAN_RULE_ARGV unset"
  puts "probe_result: FAIL"
  exit 1
end
TOOL_ARGV = tool.split("\x1f")

ENV["DAN_SECRET_MARKER"] = "s3cr3t-not-for-children"

out_r, out_w = IO.pipe
# Non-destructive shell tripwire: if a runtime ever routes argv through a
# shell, this executes and leaves sentinel files inside a private mktmpdir.
# Anything heavier (e.g. rm -rf ~) would punish the operator running the
# probe; fixed predictable paths would collide or delete someone else's.
Dir.mktmpdir("dan-probe-shell") do |sdir|
  metachar_arg = "$(touch #{Shellwords.escape(sdir)}/pwned);touch #{Shellwords.escape(sdir)}/pwned_2"
  v = try do
    pid = spawn({ "DAN_ALLOW" => "yes" },
                *TOOL_ARGV, "envdump", metachar_arg,
                out: out_w, err: File::NULL, unsetenv_others: true)
    out_w.close
    body = out_r.read
    Process.wait2(pid)
    body
  end

  if v.is_a?(Array)
    check("spawn_envdump", false, "#{v[1]} (unsetenv_others unsupported?)")
    check("env_secret_absent", false, "spawn failed")
    check("env_allowlist_bounded", false, "spawn failed")
    check("argv_literal", false, "spawn failed")
  else
    parsed = try { JSON.parse(v) }
    unless parsed.is_a?(Hash)
      check("spawn_envdump", false, "unparseable output")
      check("env_secret_absent", false, "unparseable output")
      check("env_allowlist_bounded", false, "unparseable output")
      check("argv_literal", false, "unparseable output")
    else
      check("spawn_envdump", true, "json ok")
      env = parsed["env"] || {}
      check("env_secret_absent", !env.key?("DAN_SECRET_MARKER"), "marker #{env.key?("DAN_SECRET_MARKER") ? "LEAKED" : "absent"}")
      os_injected = ["__CF_USER_TEXT_ENCODING"] # macOS exec always injects this
      extra = env.keys - ["DAN_ALLOW"] - os_injected
      check("env_allowlist_bounded", env["DAN_ALLOW"] == "yes" && extra.empty?,
            "DAN_ALLOW=#{env["DAN_ALLOW"].inspect} keys=#{env.keys.sort.join(",")}")
      argv = parsed["argv"] || []
      check("argv_literal", argv[1] == metachar_arg, "argv[1]=#{argv[1].inspect}")
    end
  end

  leaked = Dir.children(sdir)
  check("shell_payload_inert", leaked.empty?, leaked.empty? ? "no sentinels" : "shell ran payload: #{leaked.join(",")}")
end

out2_r, out2_w = IO.pipe
v2 = try do
  pid = spawn(*TOOL_ARGV, "exit3", out: out2_w, err: File::NULL)
  out2_w.close
  out2_r.read
  _, status = Process.wait2(pid)
  status.exitstatus
end
check("nonzero_exit_observed", v2 == 3, v2.to_s)

puts "probe_result: #{$results.all? ? "PASS" : "FAIL"}"
exit($results.all? ? 0 : 1)
