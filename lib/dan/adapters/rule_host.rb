# frozen_string_literal: true

require_relative "../domain/freeze"
require_relative "../policy/config"
require_relative "../readiness/contract"
require_relative "../schema/canonical_json"
require_relative "../schema/validator"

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
    # Production process/clock collaborator for the regex-free, native
    # build path. It is an explicit instance object whose methods wrap the
    # Process class methods, so pinned Spinel can resolve the calls through
    # an ordinary class method table while tests can still inject a
    # Process-compatible collaborator.
    class SystemProcess
      def spawn(env, command, *arguments, **options)
        Process.spawn(env, command, *arguments, **options)
      end

      def waitpid2(pid, flags)
        Process.waitpid2(pid, flags)
      end

      def kill(signal, pid)
        Process.kill(signal, pid)
      end

      def clock_gettime(clock_id)
        Process.clock_gettime(clock_id)
      end
    end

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

      def initialize(registrations:, process: nil, deadline_monotonic: nil)
        index = {}
        registrations.each do |registration|
          # `===` is the unspoofable ancestry check — Module#=== consults
          # the real class chain, so an impostor whose singleton
          # `instance_of?` lies still fails — while `instance_of?` keeps
          # the exact-class contract for honest objects (a CustomRule
          # subclass could override member readers). freeze_registration
          # then normalizes every member into a private plain copy
          # before validating it, so a lying method on a member object
          # can never desync validated data from stored data.
          unless Policy::CustomRule === registration &&
                 registration.instance_of?(Policy::CustomRule)
            raise ArgumentError, "registrations must be Policy::CustomRule values"
          end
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
        @process = process || SystemProcess.new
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

        limits = registration.limits
        # The request bound is a resource bound measured at bound cost:
        # bounded_size aborts past the declared limit (and at the
        # contract depth bound) without materializing the document, so
        # an oversized request is rejected before O(size) serialization
        # and allocation work — never after it.
        size = Schema::CanonicalJson.bounded_size(request, limits.max_request_bytes, Schema::Validator::MAX_DEPTH)
        return failure unless size.is_a?(Integer) && size <= limits.max_request_bytes

        payload = JSON.generate(request)
        return failure if payload.bytesize > limits.max_request_bytes

        deadline = effective_deadline(limits.max_wall_ms)
        return failure if deadline <= monotonic_now

        exchange = exchange(registration, payload, limits, deadline)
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
      rescue SystemCallError, IOError, JSON::ParserError, JSON::GeneratorError, EncodingError, Schema::Error
        failure
      end

      private

      # The host holds only immutable registration data. Every member is
      # read exactly once into a local — a member read twice could answer
      # validation and storage differently — then rebuilt as a private
      # plain value whose content checks all run on the stored copy, so
      # no overridden method on a caller object can desync validated
      # data from stored data. The caller's own objects are neither
      # mutated nor frozen.
      def freeze_registration(registration)
        id = frozen_string(registration.id, "id")
        version = registration.version
        argv = frozen_array(registration.argv, "argv")
        env_allowlist = frozen_array(registration.env_allowlist, "env_allowlist")
        inputs = frozen_array(registration.inputs, "inputs")
        limits = frozen_limits(registration.limits)
        validate_version!(version)
        validate_argv!(argv)
        validate_env_names!(env_allowlist)
        Policy::CustomRule.new(
          id: id, version: version, argv: argv,
          env_allowlist: env_allowlist, inputs: inputs, limits: limits
        ).freeze
      end

      # Private frozen plain-String copy of one member. `===` is the
      # unspoofable ancestry check — Module#=== consults the real class
      # chain, so a singleton `instance_of?`/`is_a?` planted on the
      # object cannot lie to it — and `instance_of?` keeps the
      # exact-class contract for honest objects (subclass instances are
      # rejected). `String.new` copies the content of a real String
      # without dispatching to `to_str`, `dup` or any other overridable
      # method, leaving the caller's singleton methods behind. The copy
      # is retagged UTF-8 and must decode: stored strings flow into
      # canonical-JSON digests (argv_digest) and spawn arguments, where
      # undecodable bytes would raise Schema::Error mid-observe instead
      # of failing at registration.
      def frozen_string(value, field)
        unless String === value && value.instance_of?(String)
          raise ArgumentError, "registration " + field + " must be a plain String"
        end
        copy = String.new(value)
        copy.force_encoding(Encoding::UTF_8)
        unless copy.valid_encoding?
          raise ArgumentError, "registration " + field + " must be valid UTF-8"
        end
        copy.freeze()
      end

      # Private deep-frozen plain-Array copy of a flat String member
      # (variable and fact names, argv parts — never values). `[*values]`
      # splats the real elements of a real Array without consulting
      # `to_ary`/`to_a`/`each`, and every element is rebuilt through
      # frozen_string — the stored array contains only plain validated
      # Strings however the caller's array lies about itself.
      def frozen_array(values, field)
        unless Array === values && values.instance_of?(Array)
          raise ArgumentError, "registration " + field + " must be an Array of Strings"
        end
        copy = [*values].map { |element| frozen_string(element, field) }
        Domain.deep_freeze(copy)
      end

      # The registration version is the lookup key and the recorded
      # externalExecution.executable.version: dan.rule/v1 ruleRef and
      # dan.selection-record/v1 both require an integer in
      # 1..4294967295, so a String or out-of-range version can never
      # match a schema-valid request or produce valid metadata — it
      # fails at registration. `Integer ===` is unspoofable (Integer is
      # not subclassable) and an Integer carries no singleton methods,
      # so the range comparison itself is honest.
      def validate_version!(version)
        return if Integer === version && version >= 1 && version <= 4_294_967_295

        raise ArgumentError, "registration version must be a plain Integer within 1..4294967295"
      end

      def validate_argv!(argv)
        # argv is already a private plain-String array (frozen_array):
        # these checks run on the stored copy. Spawn raises
        # ArgumentError (not SystemCallError) on NUL bytes and
        # PATH-searches a name without `/`; both must fail at
        # registration, never mid-exchange — the same fail-early
        # contract as validate_env_names!.
        if argv.empty?
          raise ArgumentError, "registration argv must be a non-empty Array of Strings"
        end
        if argv.any? { |part| part.include?("\0") }
          raise ArgumentError, "registration argv elements must not contain NUL bytes"
        end
        return if argv[0].include?("/")

        raise ArgumentError, "registration argv[0] must be an explicit executable path"
      end

      # env_allowlist entries are environment variable names in the
      # dan.config/v1 envName grammar (`^[A-Za-z_][A-Za-z0-9_]{0,127}$`).
      # A name outside that grammar — a leading digit, whitespace or
      # control characters, `=`/NUL, or over-length — makes ENV.key?
      # raise mid-exchange and diverges from the schema contract, so it
      # fails at registration, before any pipe or process exists.
      def validate_env_names!(names)
        return if names.all? { |name| name.match?(/\A[A-Za-z_][A-Za-z0-9_]{0,127}\z/) }

        raise ArgumentError, "registration env_allowlist must contain valid environment variable names"
      end

      # The stored limits are a private RuleLimits whose members are
      # plain Integers inside the documented schema ranges — a
      # non-RuleLimits limits object or a spoofed scalar member would
      # flow shared, mutable or comparison-lying values into every
      # observation and is rejected outright. `===` is the unspoofable
      # ancestry check, `instance_of?` keeps the exact-class contract
      # for honest objects, and each member is read once into the fresh
      # RuleLimits so a lying reader cannot desync check and storage.
      # `Integer ===` is unspoofable and an Integer cannot carry
      # singleton methods, so the range checks are honest too.
      def frozen_limits(limits)
        unless Policy::RuleLimits === limits &&
               limits.instance_of?(Policy::RuleLimits)
          raise ArgumentError, "registration limits must be a Policy::RuleLimits"
        end

        members = {
          max_request_bytes: limits.max_request_bytes,
          max_response_bytes: limits.max_response_bytes,
          max_wall_ms: limits.max_wall_ms,
          max_stderr_bytes: limits.max_stderr_bytes
        }
        members.each do |field, value|
          unless Integer === value && LIMIT_RANGES.fetch(field).cover?(value)
            raise ArgumentError, "registration limits members must be plain Integers within their schema ranges"
          end
        end

        Policy::RuleLimits.new(**members).freeze
      end

      def monotonic_now
        @process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # The exchange deadline nests the rule limit inside an optional
      # outer monotonic deadline as one absolute clock value. Anchoring
      # it at a single read is what keeps the nesting honest: a relative
      # budget re-anchored at a later read would let the child's
      # deadline drift past @deadline_monotonic by the gap between the
      # two reads. A deadline already at/past now fails before spawning.
      def effective_deadline(max_wall_ms)
        deadline = monotonic_now + max_wall_ms / 1000.0
        return deadline if @deadline_monotonic.nil?

        [@deadline_monotonic, deadline].min
      end

      # Runs one bounded exchange. Returns [response_hash, observation] on
      # success or nil on any failure; the child process group is always
      # cleaned up and reaped before returning.
      def exchange(registration, payload, limits, deadline)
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

          pump_status, out, stderr_total = pump_streams(stdin_w, payload, stdout_r, stderr_r, limits, deadline)
          stdin_w.close unless stdin_w.closed?
          return abort_and_fail(pid) unless pump_status == :ok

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

      # Pumps one bounded exchange: writes the request through stdin
      # while draining stdout and stderr, all inside a single
      # deadline-bounded select loop. The write and the reads must
      # interleave — a rule that emits early output while the request
      # still exceeds pipe capacity would otherwise deadlock (parent
      # blocked writing stdin, child blocked writing its output) and a
      # valid exchange would fail as a timeout. stdin gets EOF as soon
      # as the request is fully written; a child that closes stdin
      # early just stops the write leg, and its exit status and output
      # decide the outcome. stdout over limits.max_response_bytes or
      # stderr over limits.max_stderr_bytes aborts the exchange; raw
      # stderr is counted and discarded (never retained or forwarded).
      # Returns [status, stdout_bytes, stderr_total].
      def pump_streams(stdin_w, payload, stdout_r, stderr_r, limits, deadline)
        out = +""
        stderr_total = 0
        offset = 0
        total = payload.bytesize
        readers = { stdout_r => :stdout, stderr_r => :stderr }
        writers = [stdin_w]
        until readers.empty? && writers.empty?
          remaining = deadline - monotonic_now
          return [:timeout, out, stderr_total] if remaining <= 0

          ready = IO.select(readers.keys, writers, nil, remaining)
          return [:timeout, out, stderr_total] if ready.nil?

          remaining = deadline - monotonic_now
          return [:timeout, out, stderr_total] if remaining <= 0

          ready[1].each do |io|
            begin
              written = io.write_nonblock(payload.byteslice(offset, total - offset))
              offset += written
            rescue IO::WaitWritable
              next
            rescue Errno::EPIPE, IOError
              writers.delete(io)
              io.close unless io.closed?
              next
            end
            if offset >= total
              writers.delete(io)
              io.close unless io.closed?
            end
          end
          ready[0].each do |io|
            begin
              chunk = io.readpartial(READ_CHUNK_BYTES)
            rescue EOFError, IOError
              readers.delete(io)
              next
            end
            if readers[io] == :stdout
              out << chunk
              return [:stdout_limit, out, stderr_total] if out.bytesize > limits.max_response_bytes
            else
              stderr_total += chunk.bytesize
              return [:stderr_limit, out, stderr_total] if stderr_total > limits.max_stderr_bytes
            end
          end
        end
        remaining = deadline - monotonic_now
        return [:timeout, out, stderr_total] if remaining <= 0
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
          remaining = deadline - monotonic_now
          return [:timeout, nil] if remaining <= 0
          return [:exited, waited[1]] if waited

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
