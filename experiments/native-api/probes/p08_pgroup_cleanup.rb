# frozen_string_literal: true

# Probe: process-group cleanup (technical-spec §7.1 — "abort and clean up
# process groups where supported"). The leader is spawned with pgroup: true
# and itself spawns a grandchild; killing the group must reap both. An
# unverified cleanup is a failure, not a silent pass. Two scenarios are
# exercised: a cooperative group reaped by TERM(-pgid), and a
# TERM-resistant grandchild that survives group TERM and is reaped only by
# the KILL(-pgid) escalation the abort path depends on.

require "tmpdir"

$results = []

def check(id, pass, detail)
  $results << pass
  puts "check #{id}: #{pass ? "PASS" : "FAIL"} — #{detail}"
end

def alive?(pid)
  Process.kill(0, pid)
  true
rescue Errno::ESRCH
  false
rescue Errno::EPERM
  true # process exists but we may not signal it — that is alive, not reaped
rescue StandardError
  nil
end

# Bounded wait for a pid to disappear; returns the last alive?-style value
# (false once reaped, last observed value on timeout).
def wait_dead(pid, timeout = 2.0)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  a = alive?(pid)
  while a != false && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    sleep 0.05
    a = alive?(pid)
  end
  a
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
      group_verified = pgid == leader
      check("pgroup_established", group_verified, "pgid==pid: #{group_verified}") if pgid

      gpid = File.exist?(pidfile) ? File.read(pidfile).to_i : 0
      check("grandchild_running", gpid > 0 && alive?(gpid), "grandchild observed")

      # Only signal the group after it is verified to be the leader's own.
      # If pgroup: true was not honored, -pgid would be our own process
      # group — signalling it would kill the probe and its caller.
      if group_verified
        Process.kill("TERM", -pgid)
      else
        begin
          Process.kill("TERM", leader)
        rescue Errno::ESRCH, Errno::EPERM
        end
      end
      Process.waitpid(leader)

      gone = gpid > 0 ? wait_dead(gpid) : true
      check("grandchild_reaped", gone == false, "alive=#{gone.inspect}")

      if gone != false && gpid > 0
        begin
          Process.kill("KILL", gpid)
        rescue Errno::ESRCH, Errno::EPERM
        end
      end
    end
  end

  # Scenario 2: a TERM-resistant group member — the abort path must
  # escalate to KILL(-pgid) to reap it. The grandchild ignores TERM
  # (spawn_ign_sleeper); the leader does not, so group TERM kills the
  # leader and leaves the grandchild running.
  pidfile2 = File.join(dir, "ign_grandchild.pid")
  out2_r, out2_w = IO.pipe

  leader2 = begin
    spawn(*TOOL_ARGV, "spawn_ign_sleeper", pidfile2, pgroup: true, out: out2_w, err: File::NULL)
  rescue StandardError => e
    check("ign_group_spawn", false, "#{e.class}: #{e.message}")
    nil
  end
  out2_w.close

  if leader2
    check("ign_group_spawn", true, "leader spawned")

    ready2 = IO.select([out2_r], nil, nil, 5) && out2_r.gets
    unless ready2
      Process.kill("KILL", leader2)
      Process.waitpid(leader2)
      check("ign_ready_handshake", false, "no READY within 5s")
    else
      check("ign_ready_handshake", true, "READY received")
      pgid2 = begin
        Process.getpgid(leader2)
      rescue StandardError => e
        check("ign_pgroup_established", false, "#{e.class}: #{e.message}")
        nil
      end
      group2_verified = pgid2 == leader2
      check("ign_pgroup_established", group2_verified, "pgid==pid: #{group2_verified}") if pgid2

      gpid2 = File.exist?(pidfile2) ? File.read(pidfile2).to_i : 0
      check("ign_grandchild_running", gpid2 > 0 && alive?(gpid2), "grandchild observed")

      if group2_verified
        Process.kill("TERM", -pgid2)
      else
        begin
          Process.kill("TERM", leader2)
        rescue Errno::ESRCH, Errno::EPERM
        end
      end
      Process.waitpid(leader2)

      # Asserting continued aliveness needs a real dwell — the grandchild
      # must still be here after the group's TERM had time to land.
      sleep 0.3
      resistant = gpid2 > 0 ? alive?(gpid2) : nil
      check("ign_term_resistant", resistant == true, "alive=#{resistant.inspect}")

      # Same safety rule as scenario 1: the group is only signalled once
      # verified to be the leader's own.
      if group2_verified && gpid2 > 0
        begin
          Process.kill("KILL", -pgid2)
        rescue Errno::ESRCH, Errno::EPERM
        end
        gone2 = wait_dead(gpid2)
        check("ign_kill_escalation", gone2 == false, "alive=#{gone2.inspect}")
      else
        check("ign_kill_escalation", false,
              "skipped: #{group2_verified ? "no grandchild pid" : "group unverified"}")
        if gpid2 > 0
          begin
            Process.kill("KILL", gpid2)
          rescue Errno::ESRCH, Errno::EPERM
          end
        end
      end
    end
  end
end

puts "probe_result: #{$results.all? ? "PASS" : "FAIL"}"
exit($results.all? ? 0 : 1)
