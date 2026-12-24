# frozen_string_literal: true

require_relative "../policy/data_source"
require_relative "../schema"
require_relative "../selection/service"
require_relative "../taisan/selector"
require_relative "../taisan/wire"
require_relative "rule_host"
require_relative "snapshot_file"

module Dan
  module Adapters
    # Direct-argv bounded Taisan selector executable boundary
    # (technical-spec section 10, docs/taisan-selector-v1.md). The command
    # reads one bounded request through EOF, resolves the policy revision
    # against one caller-configured dan.selector-policy/v1 registry, runs
    # the shared SelectionService over one caller-configured read-only
    # dan.snapshot/v1 observation under one monotonic deadline, maps the
    # selected issues to singleton Taisan proposals, writes the full
    # selection record only to an optional caller-configured sidecar, and
    # writes exactly one validated response through EOF.
    module TaisanSelector
      MAX_POLICY_BYTES = 1_048_576
      MAX_POLICY_NODES = 65_536
      MAX_SIDECAR_BYTES = 64 * 1024 * 1024
      MAX_ARGV_COUNT = 64
      MAX_ARGV_ELEMENT_BYTES = 4_096
      MAX_ARGV_TOTAL_BYTES = 16_384
      SIDECAR_TEMP_ATTEMPTS = 16
      SIDECAR_LOCK_POLL_SECONDS = 0.01
      SIDECAR_ROLLBACK_LOCK_ATTEMPTS = 8
      SIDECAR_NAME_MAX_BYTES = 255
      SIDECAR_TEMP_INFIX = ".tmp."
      SIDECAR_BACKUP_INFIX = ".bak."
      SIDECAR_RANDOM_BYTES = 16
      SIDECAR_TEMP_FLAGS = File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW | File::BINARY
      CONTROL_CHARS = /[\u0000-\u001f\u007f-\u009f]/.freeze
      ARGV_OPTIONS = %w[--policy --snapshot --sidecar].freeze
      private_constant :CONTROL_CHARS, :ARGV_OPTIONS

      Options = Data.define(:policy, :snapshot, :sidecar)
      PolicyRead = Data.define(:value, :failure)
      SidecarInstall = Data.define(:backup, :installed_identity)

      module_function

      # Runs one invocation against the supplied streams and clock. Wire
      # responses (success or failure) exit 0; invalid argv exits 64 with
      # no wire output; a stdio transport error exits 74.
      def run(argv:, stdin:, stdout:, stderr:, clock:)
        options =
          begin
            parse_argv(argv)
          rescue ArgumentError, StandardError
            write_argv_error(stderr)
            return 64
          end
        bytes =
          begin
            read_request(stdin)
          rescue IOError, SystemCallError
            write_read_error(stderr)
            return 74
          end
        text = handle(request_bytes: bytes, options: options, clock: clock)
        begin
          stdout.write(text)
          stdout.flush if stdout.respond_to?(:flush)
        rescue IOError, SystemCallError
          write_response_error(stderr)
          return 74
        end
        0
      end

      def parse_argv(argv)
        raise ArgumentError unless argv.is_a?(Array)
        raise ArgumentError if argv.length > MAX_ARGV_COUNT

        total = 0
        argv.each do |arg|
          raise ArgumentError unless arg.is_a?(String)

          utf8 = arg.dup.force_encoding(Encoding::UTF_8)
          raise ArgumentError unless utf8.valid_encoding?
          raise ArgumentError if utf8.bytesize < 1 || utf8.bytesize > MAX_ARGV_ELEMENT_BYTES
          raise ArgumentError if CONTROL_CHARS.match?(utf8)

          total += utf8.bytesize
          raise ArgumentError if total > MAX_ARGV_TOTAL_BYTES
        end

        values = {}
        index = 0
        while index < argv.length
          token = argv[index].dup.force_encoding(Encoding::UTF_8)
          raise ArgumentError unless token.start_with?("--")

          name, separator, inline = token.partition("=")
          raise ArgumentError unless ARGV_OPTIONS.include?(name)

          if separator == "="
            value = inline
            index += 1
          else
            index += 1
            raise ArgumentError if index >= argv.length

            value = argv[index].dup.force_encoding(Encoding::UTF_8)
            raise ArgumentError if value.start_with?("--")

            index += 1
          end
          raise ArgumentError if value.empty?
          raise ArgumentError if value.bytesize > MAX_ARGV_ELEMENT_BYTES
          raise ArgumentError if CONTROL_CHARS.match?(value)

          key = name[2..]
          raise ArgumentError if values.key?(key)

          values[key] = value
        end
        unless values.key?("policy") && values.key?("snapshot")
          raise ArgumentError
        end

        sidecar = values["sidecar"]
        if sidecar
          policy_path = canonical_path(values["policy"])
          snapshot_path = canonical_path(values["snapshot"])
          sidecar_path = canonical_path(sidecar)
          if sidecar_path == policy_path || sidecar_path == snapshot_path ||
             same_file?(sidecar, values["policy"]) || same_file?(sidecar, values["snapshot"])
            raise ArgumentError
          end
        end
        Options.new(policy: values["policy"], snapshot: values["snapshot"], sidecar: sidecar)
      end

      def read_request(stdin)
        stdin.binmode if stdin.respond_to?(:binmode)
        data = stdin.read(Dan::Taisan::Selector::MAX_REQUEST_BYTES + 1)
        data.nil? ? "".b : data
      end

      # Processes one already-read request byte string into the encoded
      # wire response. Never raises: unexpected failures become one
      # internal_error failure response.
      def handle(request_bytes:, options:, clock:)
        hint = nil
        deadline = nil
        begin
          parsed = Dan::Taisan::Selector.parse_request(request_bytes)
          hint = parsed.request_id_hint
          unless parsed.failure_code.nil?
            return Dan::Taisan::Selector.failure_text(hint, parsed.failure_code)
          end

          request = parsed.request
          check = Dan::Taisan::Selector.deadline_for(request["deadline_unix_ms"], clock)
          unless check.failure_code.nil?
            return Dan::Taisan::Selector.failure_text(hint, check.failure_code)
          end
          deadline = check.deadline
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)

          policy_read = read_policy(options.policy, deadline, clock)
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
          unless policy_read.failure.nil?
            return failure_or_deadline(hint, policy_read.failure, deadline, clock)
          end
          registry = policy_read.value
          resolution = Dan::Taisan::Wire.resolve_policy(request: request, registry: registry)
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
          unless resolution.failure_code.nil?
            return failure_or_deadline(hint, resolution.failure_code, deadline, clock)
          end

          snap_result = Dan::Adapters::SnapshotFile.read(
            options.snapshot, require_regular: true
          )
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
          unless snap_result.ok?
            return failure_or_deadline(hint, "source_unavailable", deadline, clock)
          end
          snapshot = snap_result.value
          unless Dan::Taisan::Selector.scope_matches?(snapshot, request)
            return failure_or_deadline(hint, "source_unavailable", deadline, clock)
          end

          exclusions = Dan::Taisan::Selector.exclusions_for(request, snapshot)
          config = resolution.policy["config"]
          rule_host = build_rule_host(config, deadline)
          if rule_host == :invalid_rules
            return failure_or_deadline(hint, "invalid_request", deadline, clock)
          end
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)

          result =
            begin
              Dan::Selection::Service.run(
                snapshot: snapshot,
                config: registry["config"],
                max_candidates: request["max_candidates"],
                profile: resolution.policy["profile"],
                exclusions: exclusions,
                rule_host: rule_host,
                operational: { "request_ids" => [request["request_id"]] },
                policy_revision: Dan::Taisan::Selector.revision_text(request["policy_revision"])
              )
            rescue Schema::Error, ArgumentError
              return failure_or_deadline(hint, "invalid_request", deadline, clock)
            end
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
          unless result.failure.nil?
            return failure_or_deadline(
              hint, selection_failure_code(result.failure.reason_code), deadline, clock
            )
          end

          record = result.record
          built = Dan::Taisan::Selector.candidates_for(
            record: record, snapshot: snapshot, request: request, registry: registry
          )
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
          unless built.failure_code.nil?
            return failure_or_deadline(hint, built.failure_code, deadline, clock)
          end

          response =
            begin
              Dan::Taisan::Wire.success_response(request: request, candidates: built.candidates)
            rescue ArgumentError
              return failure_or_deadline(hint, "internal_error", deadline, clock)
            end
          unless Dan::Taisan::Selector.valid_response?(response)
            return failure_or_deadline(hint, "internal_error", deadline, clock)
          end

          text = Dan::Taisan::Selector.encode_response(response)
          if text.bytesize > Dan::Taisan::Selector::MAX_RESPONSE_BYTES
            return failure_or_deadline(hint, "member_limit", deadline, clock)
          end
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)

          unless options.sidecar.nil?
            sidecar_text = Dan::Taisan::Selector.encode_response(record.to_h)
            if sidecar_text.bytesize > MAX_SIDECAR_BYTES
              return failure_or_deadline(hint, "internal_error", deadline, clock)
            end
            return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
            install = write_sidecar(options.sidecar, sidecar_text, deadline, clock)
            case install
            when :deadline
              return failure(hint, "deadline_exceeded")
            when :failed
              return failure_or_deadline(hint, "internal_error", deadline, clock)
            end
            case settle_sidecar(options.sidecar, install, deadline, clock)
            when :ok
              nil
            when :deadline
              return failure(hint, "deadline_exceeded")
            else
              return failure_or_deadline(hint, "internal_error", deadline, clock)
            end
          end

          text
        rescue StandardError
          begin
            return failure(hint, "deadline_exceeded") if !deadline.nil? && deadline.expired?(clock)
          rescue StandardError
            nil
          end
          Dan::Taisan::Selector.failure_text(hint, "internal_error")
        end
      end

      def failure(hint, code)
        Dan::Taisan::Selector.failure_text(hint, code)
      end

      # Reaching the monotonic deadline at any stage takes precedence over
      # every other failure code the same stage may have produced.
      def failure_or_deadline(hint, code, deadline, clock)
        if deadline.expired?(clock)
          failure(hint, "deadline_exceeded")
        else
          failure(hint, code)
        end
      end

      def selection_failure_code(reason_code)
        case reason_code
        when "incomplete_observation", "mandatory_predicate_unknown", "missing_sort_fact"
          "source_unavailable"
        else
          "internal_error"
        end
      end

      def build_rule_host(config, deadline)
        rules = config.repository_policy.custom_rules
        return nil if rules.empty?

        Dan::Adapters::RuleHost.new(
          registrations: rules, deadline_monotonic: deadline.monotonic_deadline
        )
      rescue ArgumentError
        :invalid_rules
      end

      def read_policy(path, deadline, clock)
        return PolicyRead.new(value: nil, failure: "deadline_exceeded") if deadline.expired?(clock)

        bytes = read_file_bytes(path, MAX_POLICY_BYTES)
        return PolicyRead.new(value: nil, failure: "deadline_exceeded") if deadline.expired?(clock)
        return PolicyRead.new(value: nil, failure: "invalid_request") if bytes.nil?

        data =
          begin
            Dan::Policy::DataSource.load_json(
              bytes, max_bytes: MAX_POLICY_BYTES, max_nodes: MAX_POLICY_NODES
            )
          rescue Schema::Error
            return PolicyRead.new(value: nil, failure: "invalid_request")
          end
        unless data.is_a?(Hash)
          return PolicyRead.new(value: nil, failure: "invalid_request")
        end

        PolicyRead.new(value: data, failure: nil)
      rescue StandardError
        PolicyRead.new(value: nil, failure: "invalid_request")
      end

      def read_file_bytes(path, max_bytes)
        data = Dan::Adapters::SnapshotFile.read_regular_bytes(path, max_bytes)
        data = "".b if data.nil?
        return nil if data.bytesize > max_bytes

        data
      rescue SystemCallError, IOError
        nil
      end

      # Installs the sidecar atomically and returns SidecarInstall (the
      # installed sidecar whose prior-evidence backup is retained until the
      # final deadline check and cleanup), :deadline or :failed. The install
      # and in-lock rollback run under an advisory lock on the sidecar
      # directory so concurrent selector invocations sharing a sidecar path
      # cannot interleave an install with another invocation's rollback. A
      # rollback restores prior evidence (or removes the newly installed
      # file) only when the path still refers to this invocation's installed
      # inode, so it never deletes another invocation's or a pre-existing
      # file by name.
      def write_sidecar(path, bytes, deadline, clock)
        tmp = nil
        io = nil
        backup = nil
        keep_backup = false
        installed_identity = nil
        installed = false
        result = :failed
        begin
          tmp, io = create_sidecar_temp(path)
          io.write(bytes)
          io.close
          io = nil
          lock_status = with_sidecar_lock(path, deadline, clock) do
            if deadline.expired?(clock)
              result = :deadline
            else
              backup = create_sidecar_backup(path)
              stat = File.stat(tmp)
              installed_identity = [stat.dev, stat.ino]
              File.rename(tmp, path)
              tmp = nil
              installed = true
              if deadline.expired?(clock)
                backup = rollback_installed(path, backup, installed_identity)
                keep_backup = !backup.nil?
                installed = false
                result = :deadline
              else
                keep_backup = true
                result = SidecarInstall.new(
                  backup: backup, installed_identity: installed_identity
                )
              end
            end
          end
          result = :deadline if lock_status == :deadline
        rescue StandardError
          # Any exception after install (including an injected clock error)
          # must roll back; locked_rollback_installed re-acquires the
          # directory lock because the install lock was already released.
          if installed
            begin
              backup = locked_rollback_installed(path, backup, installed_identity)
            rescue StandardError
              nil
            end
            keep_backup = !backup.nil?
            installed = false
          end
          result = :failed
        ensure
          begin
            io.close if !io.nil? && !io.closed?
          rescue IOError, SystemCallError
            nil
          end
          discard_sidecar_file(tmp)
          discard_sidecar_file(backup) unless keep_backup
        end
        result
      end

      # Finalizes an installed sidecar after the install lock was released:
      # runs the last monotonic deadline check before discarding the
      # prior-evidence backup. An expired deadline rolls the install back
      # (restoring prior evidence or removing this invocation's inode) and
      # returns :deadline; a backup cleanup failure also rolls back and
      # returns :failed instead of reporting success.
      def settle_sidecar(path, install, deadline, clock)
        if deadline.expired?(clock)
          locked_rollback_installed(path, install.backup, install.installed_identity)
          return :deadline
        end
        return :ok if discard_sidecar_file(install.backup)

        locked_rollback_installed(path, install.backup, install.installed_identity)
        deadline.expired?(clock) ? :deadline : :failed
      rescue StandardError
        # Any unexpected failure after install (including an injected clock
        # error in the final deadline check) must still attempt rollback so
        # no installed sidecar or prior-evidence backup is silently left.
        begin
          locked_rollback_installed(path, install.backup, install.installed_identity)
        rescue StandardError
          nil
        end
        :failed
      end

      # Rolls back the installed sidecar while the caller already holds the
      # sidecar directory lock and returns the backup path to retain for
      # recovery, or nil when the backup was consumed or never existed.
      def rollback_installed(path, backup, installed_identity)
        outcome = rollback_sidecar(path, backup, installed_identity)
        rollback_preserved?(outcome) ? backup : nil
      end

      # Rolls back the installed sidecar under the sidecar directory
      # advisory lock. A rollback of an already-installed sidecar must not
      # be skipped because the deadline expired, so the lock wait is bounded
      # by the fixed rollback budget instead. Returns the backup path to
      # retain for recovery when the lock could not be acquired within that
      # budget (the caller's backup is preserved untouched).
      def locked_rollback_installed(path, backup, installed_identity)
        outcome = nil
        acquired = with_sidecar_dir_lock(path) do
          outcome = rollback_installed(path, backup, installed_identity)
        end
        acquired ? outcome : backup
      end

      # Acquires the sidecar directory advisory lock for an in-lock
      # rollback of an installed sidecar. The invocation deadline may
      # already have expired, so non-blocking retries are bounded by a
      # fixed short rollback budget (a fixed number of retries with the
      # same poll interval): a rollback must never block indefinitely on a
      # lock holder. Returns false when the lock could not be acquired
      # within that budget.
      def with_sidecar_dir_lock(path)
        handle = File.open(File.dirname(path), File::RDONLY)
        locked = false
        begin
          locked = handle.flock(File::LOCK_EX | File::LOCK_NB)
          unless locked
            attempts = 0
            until locked || attempts >= SIDECAR_ROLLBACK_LOCK_ATTEMPTS
              attempts += 1
              sleep(SIDECAR_LOCK_POLL_SECONDS)
              locked = handle.flock(File::LOCK_EX | File::LOCK_NB)
            end
            return false unless locked
          end
          yield
          true
        ensure
          if locked
            begin
              handle.flock(File::LOCK_UN)
            rescue IOError, SystemCallError
              nil
            end
          end
          begin
            handle.close unless handle.closed?
          rescue IOError, SystemCallError
            nil
          end
        end
      end

      # Acquires the sidecar-directory advisory lock without blocking past
      # the invocation deadline. Returns :deadline when the deadline
      # expires while waiting; otherwise yields under the lock and returns
      # :ok (the yielded block's own return value is not used).
      def with_sidecar_lock(path, deadline, clock)
        handle = File.open(File.dirname(path), File::RDONLY)
        locked = false
        begin
          locked = handle.flock(File::LOCK_EX | File::LOCK_NB)
          until locked
            remaining = deadline.monotonic_deadline - clock.monotonic
            return :deadline if remaining <= 0
            sleep([SIDECAR_LOCK_POLL_SECONDS, remaining].min)
            locked = handle.flock(File::LOCK_EX | File::LOCK_NB)
          end
          yield
          :ok
        ensure
          if locked
            begin
              handle.flock(File::LOCK_UN)
            rescue IOError, SystemCallError
              nil
            end
          end
          begin
            handle.close unless handle.closed?
          rescue IOError, SystemCallError
            nil
          end
        end
      end

      def create_sidecar_temp(path)
        require "securerandom"
        attempts = 0
        loop do
          candidate = sidecar_sibling_path(path, SIDECAR_TEMP_INFIX)
          begin
            io = File.open(candidate, SIDECAR_TEMP_FLAGS, 0o600)
            return [candidate, io]
          rescue Errno::EEXIST
            attempts += 1
            raise if attempts >= SIDECAR_TEMP_ATTEMPTS
          end
        end
      end

      # Hidden sibling path in the destination directory whose basename
      # stays within the common 255-byte NAME_MAX: the destination basename
      # prefix is truncated on a UTF-8 character boundary when needed while
      # the dot prefix, role infix and random hex keep siblings recognizable
      # and unique.
      def sidecar_sibling_path(path, infix)
        dir = File.dirname(path)
        base = File.basename(path)
        suffix = infix + SecureRandom.hex(SIDECAR_RANDOM_BYTES)
        budget = SIDECAR_NAME_MAX_BYTES - 1 - suffix.bytesize
        prefix = base.byteslice(0, budget) || ""
        prefix = prefix.scrub("") unless prefix.valid_encoding?
        File.join(dir, "." + prefix + suffix)
      end

      # Preserves pre-existing sidecar evidence without replacing the path:
      # a hard link for regular files, a matching symlink for symlinks.
      # Directories and other non-regular destinations (FIFO, socket, device)
      # fail before install so they are never replaced or unlinked.
      def create_sidecar_backup(path)
        stat =
          begin
            File.lstat(path)
          rescue Errno::ENOENT
            return nil
          end
        raise Errno::EINVAL, path unless stat.file? || stat.symlink?

        require "securerandom"
        attempts = 0
        loop do
          candidate = sidecar_sibling_path(path, SIDECAR_BACKUP_INFIX)
          begin
            if stat.symlink?
              File.symlink(File.readlink(path), candidate)
            else
              File.link(path, candidate)
            end
            return candidate
          rescue Errno::EEXIST
            attempts += 1
            raise if attempts >= SIDECAR_TEMP_ATTEMPTS
          end
        end
      end

      # Returns :restored when the destination was rolled back,
      # :not_ours / :not_ours_preserved when another file replaced the
      # installed inode (left untouched; backup preserved when present),
      # :failed_preserved when an IO error left the backup in place as the
      # only recoverable copy of prior evidence, or :failed when there was
      # no backup to preserve.
      def rollback_sidecar(path, backup, installed_identity)
        current =
          begin
            File.lstat(path)
          rescue SystemCallError
            nil
          end
        unless !current.nil? && current.dev == installed_identity[0] &&
               current.ino == installed_identity[1]
          return backup.nil? ? :not_ours : :not_ours_preserved
        end
        if backup.nil?
          File.unlink(path)
        else
          File.rename(backup, path)
        end
        :restored
      rescue SystemCallError, IOError
        backup.nil? ? :failed : :failed_preserved
      end

      def rollback_preserved?(rollback)
        rollback == :failed_preserved || rollback == :not_ours_preserved
      end

      # Best-effort unlink used for temp cleanup on failure paths and for
      # backup cleanup on the success path; returns true when the file is
      # gone (or there was nothing to remove) and false when an unlink error
      # left it behind.
      def discard_sidecar_file(path)
        return true if path.nil?

        begin
          File.unlink(path)
          true
        rescue Errno::ENOENT
          true
        rescue SystemCallError
          false
        end
      end

      def canonical_path(path)
        expanded = File.expand_path(path)
        begin
          File.realpath(expanded)
        rescue SystemCallError
          begin
            File.join(File.realpath(File.dirname(expanded)), File.basename(expanded))
          rescue SystemCallError
            expanded
          end
        end
      end

      def same_file?(a, b)
        File.identical?(a, b)
      rescue SystemCallError
        false
      end

      def write_argv_error(stderr)
        stderr.write("dan-selector: invalid arguments\n")
        stderr.flush if stderr.respond_to?(:flush)
      rescue IOError, SystemCallError
        nil
      end

      def write_read_error(stderr)
        stderr.write("dan-selector: request read failed\n")
        stderr.flush if stderr.respond_to?(:flush)
      rescue IOError, SystemCallError
        nil
      end

      def write_response_error(stderr)
        stderr.write("dan-selector: response write failed\n")
        stderr.flush if stderr.respond_to?(:flush)
      rescue IOError, SystemCallError
        nil
      end
    end
  end
end
