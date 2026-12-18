# frozen_string_literal: true

# Probe: process-group cleanup (technical-spec §7.1 — "abort and clean up
# process groups where supported"). The leader is spawned with pgroup: true
# and itself spawns a grandchild; killing the group must reap both. An
# unverified cleanup is a failure, not a silent pass.

require "tmpdir"

$results = []

def check(id, pass, detail)
  $results << pass
  puts "check #{id}: #{pass ? "PASS" : "FAIL"} — #{detail}"
end

def alive?(pid)
  Process.kill(0, pid)
  true
rescue Errno::ESRCH, Errno::EPERM
  false
rescue StandardError
  nil
end

tool = ENV["DAN_RULE_ARGV"]
if tool.nil?
  puts "check pgroup: NOT RUN — DAN_RULE_ARGV unset"
  puts "probe_result: FAIL"
  exit 1
end
TOOL_ARGV = tool.split("\x1f")

Dir.mktmpdir("dan-probe-pgroup") do |dir|
  pidfile = File.join(dir, "grandchild.pid")
  out_r, out_w = IO.pipe

  leader = begin
    spawn(*TOOL_ARGV, "spawn_sleeper", pidfile, pgroup: true, out: out_w, err: File::NULL)
  rescue StandardError => e
    check("pgroup_spawn", false, "#{e.class}: #{e.message}")
    leader = nil
  end
  out_w.close

  if leader
    check("pgroup_spawn", true, "leader spawned")

    ready = IO.select([out_r], nil, nil, 5) && out_r.gets
    unless ready
      Process.kill("KILL", leader)
      Process.waitpid(leader)
      check("ready_handshake", false, "no READY within 5s")
    else
      check("ready_handshake", true, "READY received")
      pgid = begin
        Process.getpgid(leader)
      rescue StandardError => e
        check("pgroup_established", false, "#{e.class}: #{e.message}")
        nil
      end
      check("pgroup_established", pgid == leader, "pgid==pid: #{pgid == leader}") if pgid

      gpid = File.exist?(pidfile) ? File.read(pidfile).to_i : 0
      check("grandchild_running", gpid > 0 && alive?(gpid), "grandchild observed")

      Process.kill("TERM", -pgid)
      Process.waitpid(leader)

      # give the group signal delivery a moment, then verify
      sleep 0.2
      gone = alive?(gpid)
      check("grandchild_reaped", gone == false, "alive=#{gone.inspect}")

      if gone != false
        begin
          Process.kill("KILL", gpid)
        rescue Errno::ESRCH
        end
      end
    end
  end
end

puts "probe_result: #{$results.all? ? "PASS" : "FAIL"}"
exit($results.all? ? 0 : 1)
