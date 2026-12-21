# frozen_string_literal: true

require_relative "../domain/freeze"
require_relative "../policy/config"
require_relative "../readiness/contract"
require_relative "../schema/canonical_json"

module Dan
  module Adapters
    # Bounded external custom-rule host adapter for dan.rule/v1
    # (technical-spec section 7.1, docs/custom-rule-host-v1.md). This is
    # the explicit IO boundary: Core's Readiness::Engine stays pure and
    # calls observe(request). Every boundary failure — spawn error,
    # nonzero exit, timeout, oversize output, malformed response,
    # lingering process group or unverified cleanup — returns an
    # Observation with a nil response so the Engine records UNKNOWN,
    # never PASS and never a silent fallback.
    class RuleHost
      ARGV_DIGEST_PREFIX = "dan.rule-argv/v1:"
      INPUT_DIGEST_PREFIX = "dan.rule-input/v1:"

      # Documented schema ranges for limits members
      # (docs/custom-rule-host-v1.md): the host rejects a registration
      # whose limits step outside the contract even when the loader did
      # not schema-check them.
      LIMIT_RANGES = {
        max_request_bytes: 1..16_777_216,
        max_response_bytes: 1..16_777_216,
        max_wall_ms: 1..300_000,
        max_stderr_bytes: 1..1_048_576
      }.freeze

      # Frozen credential denylist: these variables are never forwarded to
      # a child process, even when a registration allowlists them.
      CREDENTIAL_ENV_NAMES = %w[
        GITHUB_TOKEN GH_TOKEN GITHUB_ENTERPRISE_TOKEN GITLAB_TOKEN
        CI_JOB_TOKEN
      ].freeze
      CREDENTIAL_ENV_PREFIXES = %w[TAISAN_ DAN_SECRET].freeze

      READ_CHUNK_BYTES = 8192
      KILL_GRACE_MS = 200
      POLL_INTERVAL_SECONDS = 0.01

      def initialize(registrations:, process: Process, deadline_monotonic: nil)
        index = {}
        registrations.each do |registration|
          # instance_of? (not is_a?): a CustomRule subclass could override
          # member readers and feed different values to validation and to
          # freeze_registration — a validate→freeze TOCTOU.
          unless registration.instance_of?(Policy::CustomRule)
            raise ArgumentError, "registrations must be Policy::CustomRule values"
          end
          validate_identity!(registration)
          validate_argv!(registration.argv)
          frozen = freeze_registration(registration)
          # A repeated (id, version) would silently shadow the earlier
          # registration in the index; ambiguity fails at construction.
          key = [frozen.id, frozen.version]
          if index.key?(key)
            raise ArgumentError, "duplicate registration id/version"
          end
          index[key] = frozen
        end
        @registrations = index.freeze
        @process = process
        @deadline_monotonic = deadline_monotonic
      end

      # Observes one dan.rule/v1 request by running the registered explicit
      # argv once and reading one bounded response. `deadline_monotonic`
      # is an optional absolute monotonic-clock deadline (seconds) that
      # nests the per-rule max_wall_ms inside an outer invocation budget.
      def observe(request)
        require "json"
        failure = Readiness::Observation.new(response: nil, external: nil)
        return failure unless request.is_a?(Hash)

        rule_ref = request["rule"]
        return failure unless rule_ref.is_a?(Hash)

        registration = @registrations[[rule_ref["id"], rule_ref["version"]]]
        return failure if registration.nil?

        payload = JSON.generate(request)
        limits = registration.limits
        return failure if payload.bytesize > limits.max_request_bytes

        budget_ms = effective_budget_ms(limits.max_wall_ms)
        return failure if budget_ms <= 0

        exchange = exchange(registration, payload, limits, budget_ms)
        return failure if exchange.nil?

        response = exchange[0]
        observation = exchange[1]
        external = {
          "executable" => { "id" => registration.id, "version" => registration.version },
          "argv_digest" => argv_digest(registration.argv),
          "input_digest" => input_digest(payload),
          "response" => response,
          "observation" => observation
        }
        Readiness::Observation.new(
          response: Domain.deep_freeze(response),
          external: Domain.deep_freeze(external)
        )
      rescue SystemCallError, IOError, JSON::ParserError, JSON::GeneratorError, EncodingError
        failure
      end

      private

      # The host holds only immutable registration data: the stored
      # registration is a private frozen copy of every member the host
      # reads, so mutating the caller's argv, env_allowlist, inputs, id,
      # version or limits objects after construction can never change the
      # spawned executable, the forwarded environment, the applied limits
      # or the recorded digests. The caller's own objects are neither
      # mutated nor frozen.
      def freeze_registration(registration)
        validate_names!(registration.env_allowlist, "env_allowlist")
        validate_env_names!(registration.env_allowlist)
        validate_names!(registration.inputs, "inputs")
        Policy::CustomRule.new(
          id: frozen_scalar(registration.id),
          version: frozen_scalar(registration.version),
          argv: frozen_array(registration.argv),
          env_allowlist: frozen_array(registration.env_allowlist),
          inputs: frozen_array(registration.inputs),
          limits: frozen_limits(registration.limits)
        ).freeze
      end

      # The registration is indexed by (id, version) — the lookup keys
      # are wire values (a String rule id, an Integer or String version),
      # so the stored key members must be exact instances of those
      # types. A String-subclass id could spoof hash/eql? and shadow or
      # hijack another registration's index slot.
      def validate_identity!(registration)
        id_ok = registration.id.instance_of?(String)
        version_ok = registration.version.instance_of?(Integer) ||
                     registration.version.instance_of?(String)
        return if id_ok && version_ok

        raise ArgumentError, "registration id/version must be plain String/Integer values"
      end

      def validate_argv!(argv)
        # instance_of? (not is_a?): a String subclass could spoof include?
        # and slip a NUL past validation straight into spawn's
        # ArgumentError, and an Array subclass could spoof all?/any?/[]
        # to pass validation and map to hand freeze_registration a
        # dishonest copy.
        unless argv.instance_of?(Array) && !argv.empty? && argv.all? { |part| part.instance_of?(String) }
          raise ArgumentError, "registration argv must be a non-empty Array of Strings"
        end
        # Spawn raises ArgumentError (not SystemCallError) on NUL bytes; a
        # string spawn cannot exec must fail at registration, never
        # mid-exchange — the same fail-early contract as validate_env_names!.
        if argv.any? { |part| part.include?("\0") }
          raise ArgumentError, "registration argv elements must not contain NUL bytes"
        end
        return if argv[0].include?("/")

        raise ArgumentError, "registration argv[0] must be an explicit executable path"
      end

      # env_allowlist and inputs must be flat String arrays (variable and
      # fact names, never values); flat members keep the private copies
      # fully owned by the host — nested containers would share leaf
      # objects with the caller.
      def validate_names!(names, field)
        # Plain Array of plain Strings only (same instance_of? contract
        # as validate_argv!): a subclass could spoof match?/include? to
        # bypass validate_env_names!, or all?/map to pass a dishonest
        # snapshot into freeze_registration.
        return if names.instance_of?(Array) && names.all? { |name| name.instance_of?(String) }

        raise ArgumentError, "registration " + field + " must be an Array of Strings"
      end

      # env_allowlist entries are environment variable names: non-empty
      # and free of `=` and NUL bytes. A name that makes ENV.key? raise
      # must fail at registration, not mid-exchange after pipes open.
      def validate_env_names!(names)
        return if names.all? { |name| name.match?(/\A[^=\x00]+\z/) }

        raise ArgumentError, "registration env_allowlist must contain valid environment variable names"
      end

      # dup + freeze for scalar members: already-frozen values pass
      # through; otherwise a private frozen copy is stored so the caller
      # cannot mutate what the host read at construction.
      def frozen_scalar(value)
        return value if value.frozen?

        value.dup.freeze
      end

      # Private deep-frozen copy of a flat String array member.
      def frozen_array(values)
        Domain.deep_freeze(values.map(&:dup))
      end

      # The stored limits are a private RuleLimits whose members are
      # plain Integers inside the documented schema ranges — a
      # non-RuleLimits limits object or a spoofed scalar member would
      # flow shared, mutable or comparison-lying values into every
      # observation and is rejected outright. instance_of? (not is_a?):
      # a RuleLimits or Integer subclass could override member readers,
      # `coerce`, `/`, `<=` or `frozen?` to hand each call a different
      # value or to disable the bounds the members drive.
      def frozen_limits(limits)
        unless limits.instance_of?(Policy::RuleLimits)
          raise ArgumentError, "registration limits must be a Policy::RuleLimits"
        end

        members = {
          max_request_bytes: limits.max_request_bytes,
          max_response_bytes: limits.max_response_bytes,
          max_wall_ms: limits.max_wall_ms,
          max_stderr_bytes: limits.max_stderr_bytes
        }
        members.each do |field, value|
          unless value.instance_of?(Integer) && LIMIT_RANGES.fetch(field).cover?(value)
            raise ArgumentError, "registration limits members must be plain Integers within their schema ranges"
          end
        end

        Policy::RuleLimits.new(**members).freeze
      end

      def monotonic_now
        @process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # The effective wall budget nests the rule limit inside an optional
      # outer monotonic deadline; an expired budget is <= 0 and fails
      # before spawning.
      def effective_budget_ms(max_wall_ms)
        return max_wall_ms if @deadline_monotonic.nil?

        remaining_ms = ((@deadline_monotonic - monotonic_now) * 1000).floor
        remaining_ms < max_wall_ms ? remaining_ms : max_wall_ms
      end

      # Runs one bounded exchange. Returns [response_hash, observation] on
      # success or nil on any failure; the child process group is always
      # cleaned up and reaped before returning.
      def exchange(registration, payload, limits, budget_ms)
        deadline = monotonic_now + budget_ms / 1000.0
        environment, denied = child_environment(registration.env_allowlist)
        ios = []
        pid = nil
        begin
          stdin_r, stdin_w = IO.pipe
          ios.push(stdin_r, stdin_w)
          stdout_r, stdout_w = IO.pipe
          ios.push(stdout_r, stdout_w)
          stderr_r, stderr_w = IO.pipe
          ios.push(stderr_r, stderr_w)
          pid = spawn_child(registration.argv, environment, stdin_r, stdout_w, stderr_w)
          return nil if pid.nil?

          stdin_r.close
          stdout_w.close
          stderr_w.close

          write_status = write_request(stdin_w, payload, deadline)
          stdin_w.close unless stdin_w.closed?
          return abort_and_fail(pid) unless write_status == :ok

          read_status, out, stderr_total = read_streams(stdout_r, stderr_r, limits, deadline)
          return abort_and_fail(pid) unless read_status == :ok

          wait_status, child_status = wait_child(pid, deadline)
          return abort_and_fail(pid) unless wait_status == :exited

          # A clean exit with live process-group members (a forking rule)
          # is never trusted: kill the remaining group and fail.
          if group_alive?(pid)
            abort_and_fail(pid)
            return nil
          end
          return nil unless child_status.success?
          return nil if out.empty?

          response = JSON.parse(out)
          return nil unless response.is_a?(Hash)

          observation = {
            "exit_status" => child_status.exitstatus,
            "stdout_bytes" => out.bytesize,
            "stderr_bytes" => stderr_total,
            "env_denied" => denied,
            "cleanup_verified" => true
          }
          [response, observation]
        ensure
          # Defense in depth: only when an unexpected exception escapes
          # the exchange ($! set) — a normal failure return already ran
          # its single bounded TERM→KILL sequence through abort_and_fail,
          # and re-running it here would double the documented grace.
          begin
            abort_group(pid) if !pid.nil? && !$!.nil? && group_alive?(pid)
          rescue StandardError
            nil
          end
          close_all(ios)
        end
      end

      # Explicit argv without a shell: the [program, argv0] pair form
      # guarantees direct exec even when argv carries a single element, and
      # the config contract requires an explicit argv[0] path (no PATH
      # search). unsetenv_others clears the environment; pgroup isolates
      # the process group for cleanup.
      def spawn_child(argv, environment, stdin_r, stdout_w, stderr_w)
        program = argv[0]
        arguments = argv.length > 1 ? argv[1..] : []
        @process.spawn(
          environment, [program, program], *arguments,
          in: stdin_r, out: stdout_w, err: stderr_w,
          pgroup: true, unsetenv_others: true, close_others: true
        )
      rescue SystemCallError
        nil
      end

      # Environment allowlist: only declared names present in the parent
      # environment are passed; credential names and prefixes are never
      # forwarded even when allowlisted and are recorded as env_denied.
      def child_environment(names)
        environment = {}
        denied = []
        names.each do |name|
          if credential_name?(name)
            denied << name
          elsif ENV.key?(name)
            environment[name] = ENV[name]
          end
        end
        [environment, denied.uniq.sort]
      end

      def credential_name?(name)
        return true if CREDENTIAL_ENV_NAMES.include?(name)

        CREDENTIAL_ENV_PREFIXES.any? { |prefix| name.start_with?(prefix) }
      end

      # Writes the bounded request through stdin without blocking past the
      # deadline (nonblocking writes + IO.select).
      def write_request(io, payload, deadline)
        offset = 0
        total = payload.bytesize
        while offset < total
          begin
            written = io.write_nonblock(payload.byteslice(offset, total - offset))
            offset += written
          rescue IO::WaitWritable
            remaining = deadline - monotonic_now
            return :timeout if remaining <= 0

            ready = IO.select(nil, [io], nil, remaining)
            return :timeout if ready.nil?
          rescue Errno::EPIPE, IOError
            # The child closed stdin early; its exit status and output
            # decide the outcome.
            return :ok
          end
        end
        :ok
      end

      # Reads stdout and stderr through EOF with hard byte caps. Returns
      # [status, stdout_bytes, stderr_total]; raw stderr is counted and
      # discarded (never retained or forwarded).
      def read_streams(stdout_r, stderr_r, limits, deadline)
        out = +""
        stderr_total = 0
        open = { stdout_r => :stdout, stderr_r => :stderr }
        until open.empty?
          remaining = deadline - monotonic_now
          return [:timeout, out, stderr_total] if remaining <= 0

          ready = IO.select(open.keys, nil, nil, remaining)
          return [:timeout, out, stderr_total] if ready.nil?

          ready[0].each do |io|
            begin
              chunk = io.readpartial(READ_CHUNK_BYTES)
            rescue EOFError, IOError
              open.delete(io)
              next
            end
            if open[io] == :stdout
              out << chunk
              return [:stdout_limit, out, stderr_total] if out.bytesize > limits.max_response_bytes
            else
              stderr_total += chunk.bytesize
              return [:stderr_limit, out, stderr_total] if stderr_total > limits.max_stderr_bytes
            end
          end
        end
        [:ok, out, stderr_total]
      end

      # Waits for the child exit bounded by the deadline.
      def wait_child(pid, deadline)
        loop do
          begin
            waited = @process.waitpid2(pid, Process::WNOHANG)
          rescue Errno::ECHILD
            return [:error, nil]
          end
          return [:exited, waited[1]] if waited

          remaining = deadline - monotonic_now
          return [:timeout, nil] if remaining <= 0

          sleep(remaining < POLL_INTERVAL_SECONDS ? remaining : POLL_INTERVAL_SECONDS)
        end
      end

      def abort_and_fail(pid)
        abort_group(pid)
        nil
      end

      # TERM then KILL escalation on the process group, child reaping, and
      # ESRCH cleanup verification. Each phase shares one bounded
      # deadline, so the reap and group-gone waits together never exceed
      # the documented KILL_GRACE_MS grace before escalation — and never
      # again after it.
      def abort_group(pid)
        signal_group(pid, "TERM")
        deadline = monotonic_now + KILL_GRACE_MS / 1000.0
        reaped = reap_child(pid, deadline)
        gone = wait_group_gone(pid, deadline)
        unless reaped && gone
          signal_group(pid, "KILL")
          deadline = monotonic_now + KILL_GRACE_MS / 1000.0
          reaped = reap_child(pid, deadline) unless reaped
          gone = wait_group_gone(pid, deadline) unless gone
        end
        reaped && gone ? :verified : :unverified
      end

      def signal_group(pid, signal)
        @process.kill(signal, -pid)
        nil
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      def reap_child(pid, deadline)
        loop do
          begin
            waited = @process.waitpid2(pid, Process::WNOHANG)
          rescue Errno::ECHILD
            return true
          end
          return true if waited
          return false if monotonic_now >= deadline

          sleep(POLL_INTERVAL_SECONDS)
        end
      end

      def wait_group_gone(pid, deadline)
        loop do
          return true unless group_alive?(pid)
          return false if monotonic_now >= deadline

          sleep(POLL_INTERVAL_SECONDS)
        end
      end

      def group_alive?(pid)
        @process.kill(0, -pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        # The group exists but cannot be signalled: treat as alive.
        true
      end

      def close_all(ios)
        ios.each do |io|
          io.close unless io.closed?
        rescue IOError
          nil
        end
      end

      def argv_digest(argv)
        Schema::CanonicalJson.digest(ARGV_DIGEST_PREFIX, argv)
      end

      def input_digest(payload)
        require "digest"
        Digest::SHA256.hexdigest(INPUT_DIGEST_PREFIX + payload)
      end
    end
  end
end
