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
      SIDECAR_TEMP_FLAGS = File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW | File::BINARY
      CONTROL_CHARS = /[\u0000-\u001f\u007f-\u009f]/.freeze
      ARGV_OPTIONS = %w[--policy --snapshot --sidecar].freeze
      private_constant :CONTROL_CHARS, :ARGV_OPTIONS

      Options = Data.define(:policy, :snapshot, :sidecar)
      PolicyRead = Data.define(:value, :failure)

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
            return Dan::Taisan::Selector.failure_text(hint, policy_read.failure)
          end
          registry = policy_read.value
          resolution = Dan::Taisan::Wire.resolve_policy(request: request, registry: registry)
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
          unless resolution.failure_code.nil?
            return Dan::Taisan::Selector.failure_text(hint, resolution.failure_code)
          end

          snap_result = Dan::Adapters::SnapshotFile.read(options.snapshot)
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
          unless snap_result.ok?
            return failure(hint, "source_unavailable")
          end
          snapshot = snap_result.value
          unless Dan::Taisan::Selector.scope_matches?(snapshot, request)
            return failure(hint, "source_unavailable")
          end

          exclusions = Dan::Taisan::Selector.exclusions_for(request)
          config = resolution.policy["config"]
          rule_host = build_rule_host(config, deadline)
          if rule_host == :invalid_rules
            return failure(hint, "invalid_request")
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
              return failure(hint, "invalid_request")
            end
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
          unless result.failure.nil?
            return failure(hint, selection_failure_code(result.failure.reason_code))
          end

          record = result.record
          built = Dan::Taisan::Selector.candidates_for(
            record: record, snapshot: snapshot, request: request, registry: registry
          )
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
          unless built.failure_code.nil?
            return failure(hint, built.failure_code)
          end

          response =
            begin
              Dan::Taisan::Wire.success_response(request: request, candidates: built.candidates)
            rescue ArgumentError
              return failure(hint, "internal_error")
            end
          return failure(hint, "internal_error") unless Dan::Taisan::Selector.valid_response?(response)

          text = Dan::Taisan::Selector.encode_response(response)
          if text.bytesize > Dan::Taisan::Selector::MAX_RESPONSE_BYTES
            return failure(hint, "member_limit")
          end
          return failure(hint, "deadline_exceeded") if deadline.expired?(clock)

          unless options.sidecar.nil?
            sidecar_text = Dan::Taisan::Selector.encode_response(record.to_h)
            if sidecar_text.bytesize > MAX_SIDECAR_BYTES
              return failure(hint, "internal_error")
            end
            return failure(hint, "deadline_exceeded") if deadline.expired?(clock)
            unless write_sidecar(options.sidecar, sidecar_text)
              return failure(hint, "internal_error")
            end
            if deadline.expired?(clock)
              remove_sidecar(options.sidecar)
              return failure(hint, "deadline_exceeded")
            end
          end

          text
        rescue StandardError
          Dan::Taisan::Selector.failure_text(hint, "internal_error")
        end
      end

      def failure(hint, code)
        Dan::Taisan::Selector.failure_text(hint, code)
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
        data =
          begin
            File.open(path, "rb") { |io| io.read(max_bytes + 1) }
          rescue SystemCallError, IOError
            return nil
          end
        data = "".b if data.nil?
        return nil if data.bytesize > max_bytes

        data
      end

      def write_sidecar(path, bytes)
        tmp = nil
        io = nil
        begin
          tmp, io = create_sidecar_temp(path)
          io.write(bytes)
          io.close
          io = nil
          File.rename(tmp, path)
          tmp = nil
          true
        rescue SystemCallError, IOError, EncodingError
          begin
            io.close if !io.nil? && !io.closed?
          rescue IOError, SystemCallError
            nil
          end
          if tmp
            begin
              File.delete(tmp)
            rescue SystemCallError
              nil
            end
          end
          false
        end
      end

      def create_sidecar_temp(path)
        require "securerandom"
        dir = File.dirname(path)
        base = File.basename(path)
        attempts = 0
        loop do
          candidate = File.join(dir, "." + base + ".tmp." + SecureRandom.hex(16))
          begin
            io = File.open(candidate, SIDECAR_TEMP_FLAGS, 0o600)
            return [candidate, io]
          rescue Errno::EEXIST
            attempts += 1
            raise if attempts >= SIDECAR_TEMP_ATTEMPTS
          end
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

      def remove_sidecar(path)
        File.unlink(path)
      rescue SystemCallError
        nil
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
