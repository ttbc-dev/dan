# frozen_string_literal: true

require_relative "cli/options"
require_relative "adapters/snapshot_file"

module Dan
  # Command dispatch and rendering (spec section 2, section 10). Frozen
  # grammar and exit taxonomy: docs/cli-v1.md.
  module CLI
    EXIT_OK = 0
    EXIT_USAGE = 64
    EXIT_CONFIG = 65
    EXIT_SOURCE = 66
    EXIT_RECORD = 67
    EXIT_RULE_UNKNOWN = 69
    EXIT_INTERNAL = 70
    EXIT_IO = 74
    EXIT_PROTOCOL = 76
    EXIT_REPLAY_MISMATCH = 77

    MAX_RECORD_BYTES = 64 * 1024 * 1024
    MAX_RECORD_JSON_NODES = 4_000_000

    DIAGNOSTIC_SCHEMA = "dan.cli-diagnostic/v1"
    EXPLAIN_SCHEMA = "dan.cli-explain/v1"
    VALIDATE_SCHEMA = "dan.cli-validate-config/v1"

    USAGE = <<~TEXT
      Usage: dan <command> [options]

      Commands:
        select --snapshot PATH --config PATH [options]
            Run one selection over a retained dan.snapshot/v1 and print its
            dan.selection-record/v1 JSON on stdout.
        explain --issue OWNER/NAME#N (--snapshot PATH --config PATH | --record PATH) [options]
            Explain one issue's selection evidence.
        replay --record PATH
            Replay a retained dan.selection-record/v1 offline (no refresh,
            no external-rule rerun).
        validate-config --config PATH
            Validate a dan.config/v1 file (.json, .yaml, .yml).
        version
            Print the Dan version.
        help
            Show this message.

      Exit codes:
        0 ok (including a valid-empty selection), 64 usage, 65 config/policy,
        66 source/data failure, 67 invalid retained record, 69 rule unknown,
        70 internal, 74 sidecar IO, 76 incompatible protocol, 77 replay mismatch
    TEXT

    # Raised by command handlers with a frozen exit code and machine code.
    class CliError < StandardError
      attr_reader :exit_code, :code, :detail, :violations

      def initialize(exit_code, code, message, detail: nil, violations: nil)
        @exit_code = exit_code
        @code = code
        @detail = detail
        @violations = violations
        super(message)
      end
    end

    def self.run(argv, stdout: $stdout, stderr: $stderr)
      configure_output_stream(stdout)
      configure_output_stream(stderr)
      command = argv.first
      label = command_label(command)
      argv.each do |arg|
        next unless arg.is_a?(String)
        next if valid_utf8?(arg)

        # The diagnostic names the invoked command (canonical form for
        # the version/help aliases, verbatim for unknown tokens); only a
        # missing or unusable command token falls back to "dan".
        emit_error(stderr, label, EXIT_USAGE, "invalid_encoding",
                   "dan: argument is not valid UTF-8")
        return EXIT_USAGE
      end

      case command
      when "version", "--version", "-v"
        dispatch("version", stderr) do
          reject_extra_arguments!(argv[1..])
          stdout.puts "dan #{Dan::VERSION}"
          EXIT_OK
        end
      when "help", "--help", "-h"
        dispatch("help", stderr) do
          reject_extra_arguments!(argv[1..])
          stdout.puts USAGE
          EXIT_OK
        end
      when nil
        emit_error(stderr, "dan", EXIT_USAGE, "usage", "Usage: dan <command> [options]")
        EXIT_USAGE
      when "validate-config"
        dispatch("validate-config", stderr) { validate_config(argv[1..], stdout) }
      when "select"
        dispatch("select", stderr) { select_command(argv[1..], stdout) }
      when "explain"
        dispatch("explain", stderr) { explain_command(argv[1..], stdout) }
      when "replay"
        dispatch("replay", stderr) { replay_command(argv[1..], stdout) }
      else
        emit_error(
          stderr, label, EXIT_USAGE, "unknown_command",
          "dan: unknown command " + command.to_s + "\n" + USAGE
        )
        EXIT_USAGE
      end
    end

    def self.dispatch(command, stderr)
      yield
    rescue Options::UsageError => e
      emit_error(
        stderr, command, EXIT_USAGE, e.code.to_s,
        usage_message(command, e.code, e.detail), detail: e.detail
      )
      EXIT_USAGE
    rescue CliError => e
      emit_error(
        stderr, command, e.exit_code, e.code, e.message,
        detail: e.detail, violations: e.violations
      )
      e.exit_code
    rescue StandardError => e
      emit_error(
        stderr, command, EXIT_INTERNAL, "internal_error",
        "internal error: " + e.class.name + ": " + e.message
      )
      EXIT_INTERNAL
    end

    # ---- command handlers -------------------------------------------------

    def self.validate_config(args, stdout)
      opts = Options.parse_validate_config(args)
      load_config_file(opts.config)
      stdout.puts Schema::CanonicalJson.emit(
        "schema" => VALIDATE_SCHEMA,
        "valid" => true,
        "path" => opts.config,
        "message" => opts.config + ": valid dan.config/v1"
      )
      EXIT_OK
    end

    def self.select_command(args, stdout)
      opts = Options.parse_select(args)
      guard_sidecar_path!(opts.sidecar, opts) unless opts.sidecar.nil?
      config_data, config_decoded = load_config_file(opts.config)
      snapshot = load_snapshot_file(opts.snapshot)
      repo_map = load_repo_map(opts.repo_map)
      check_snapshot_scope!(snapshot, opts.repos, repo_map)
      record = run_selection(
        snapshot: snapshot, config_data: config_data, config_decoded: config_decoded,
        profile: opts.profile, max_candidates: opts.max_candidates,
        filter: opts.filter, priority: opts.priority,
        snapshot_ref: opts.snapshot_ref, policy_revision: opts.policy_revision
      )
      text = Schema::CanonicalJson.emit(record.to_h)
      write_sidecar!(opts, text + "\n") unless opts.sidecar.nil?
      stdout.puts text
      EXIT_OK
    end

    def self.explain_command(args, stdout)
      opts = Options.parse_explain(args)
      repo_map = load_repo_map(opts.repo_map)
      if opts.record.nil?
        config_data, config_decoded = load_config_file(opts.config)
        snapshot = load_snapshot_file(opts.snapshot)
        check_snapshot_scope!(snapshot, opts.repos, repo_map)
        ref = resolve_issue!(snapshot, opts.issue, repo_map)
        record = run_selection(
          snapshot: snapshot, config_data: config_data, config_decoded: config_decoded,
          profile: opts.profile, max_candidates: opts.max_candidates,
          filter: opts.filter, priority: opts.priority
        )
        doc = explain_document(record, ref, "snapshot")
      else
        record = load_record_file(opts.record)
        snapshot = record.snapshot.payload
        if snapshot.nil?
          fail!(EXIT_RECORD, "retained_snapshot_missing",
                "explain from a record requires the retained snapshot payload")
        end
        ref = resolve_issue!(snapshot, opts.issue, repo_map)
        doc = explain_document(record, ref, "record")
      end
      stdout.puts Schema::CanonicalJson.emit(doc)
      EXIT_OK
    end

    def self.replay_command(args, stdout)
      opts = Options.parse_replay(args)
      record = load_record_file(opts.record)
      result =
        begin
          Selection::Service.replay(record)
        rescue ArgumentError => e
          fail!(EXIT_RECORD, "invalid_record", "retained record cannot be replayed: " + e.message)
        rescue Schema::Error => e
          fail!(EXIT_RECORD, "invalid_record", "retained record is invalid", violations: e.violations)
        end
      unless result.failure.nil?
        if result.failure.reason_code == "replay_mismatch"
          fail!(EXIT_REPLAY_MISMATCH, "replay_mismatch",
                "replay digest does not match the retained record",
                detail: result.failure.detail)
        end
        fail!(EXIT_INTERNAL, "replay_failure",
              "replay failed: " + result.failure.reason_code.to_s, detail: result.failure.detail)
      end
      stdout.puts Schema::CanonicalJson.emit(result.record.to_h)
      EXIT_OK
    end

    # ---- shared selection path --------------------------------------------

    def self.run_selection(snapshot:, config_data:, config_decoded:, profile:,
                           max_candidates:, filter:, priority:,
                           snapshot_ref: nil, policy_revision: nil,
                           retain_snapshot: true)
      filter_arg = parse_override(filter, "filter")
      priority_arg = parse_override(priority, "priority")
      host = build_rule_host(config_decoded)
      result =
        begin
          Selection::Service.run(
            snapshot: snapshot, config: config_data,
            max_candidates: max_candidates.nil? ? Options::DEFAULT_MAX_CANDIDATES : max_candidates,
            profile: profile, filter: filter_arg, priority: priority_arg,
            rule_host: host, snapshot_ref: snapshot_ref, policy_revision: policy_revision,
            retain_snapshot: retain_snapshot
          )
        rescue Schema::Error => e
          fail!(EXIT_CONFIG, "invalid_selection_input",
                "selection input is not valid", violations: e.violations)
        rescue ArgumentError => e
          fail!(EXIT_CONFIG, "invalid_selection_input",
                "selection input is not valid: " + e.message)
        end
      raise_selection_failure!(result.failure) unless result.failure.nil?

      result.record
    end

    def self.build_rule_host(config_decoded)
      rules = config_decoded.repository_policy.custom_rules
      return nil if rules.empty?

      begin
        Adapters::RuleHost.new(registrations: rules)
      rescue ArgumentError => e
        fail!(EXIT_CONFIG, "invalid_config",
              "custom rule registration is invalid: " + e.message)
      end
    end

    def self.parse_override(value, name)
      return Selection::Service::UNSET if value.nil?

      schema_ref = name == "filter" ? "dan.config/v1#/$defs/condition" : "dan.config/v1#/$defs/priority"
      begin
        parsed = Policy::DataSource.load_json(value)
        Schema.assert_ref!(schema_ref, parsed)
        parsed
      rescue Schema::Error => e
        fail!(EXIT_CONFIG, "invalid_override", "invalid " + name + " override", violations: e.violations)
      end
    end

    def self.raise_selection_failure!(failure)
      case failure.reason_code
      when "incomplete_observation"
        fail!(EXIT_SOURCE, "incomplete_observation",
              "observation coverage is incomplete", detail: failure.detail)
      when "mandatory_predicate_unknown"
        fail!(EXIT_RULE_UNKNOWN, "mandatory_predicate_unknown",
              "a mandatory priority predicate evaluated UNKNOWN", detail: failure.detail)
      when "missing_sort_fact"
        fail!(EXIT_SOURCE, "missing_sort_fact",
              "a ranked candidate is missing its sort fact", detail: failure.detail)
      else
        fail!(EXIT_INTERNAL, "selection_failure",
              "selection failed: " + failure.reason_code.to_s, detail: failure.detail)
      end
    end

    # ---- input loading ----------------------------------------------------

    def self.load_config_file(path)
      ext = config_extension(path)
      text = read_config_text(path)
      data =
        begin
          if ext == ".json"
            Policy::DataSource.load_json(text)
          else
            Policy::DataSource.load_yaml(text)
          end
        rescue Schema::Error => e
          fail!(EXIT_CONFIG, "invalid_config",
                path + " is not a valid dan.config/v1", violations: e.violations)
        end
      check_protocol!(data, "dan.config/v1", path)
      decoded =
        begin
          Policy::Loader.config(data)
        rescue Schema::Error => e
          fail!(EXIT_CONFIG, "invalid_config",
                path + " is not a valid dan.config/v1", violations: e.violations)
        end
      [data, decoded]
    end

    def self.config_extension(path)
      ext = File.extname(path)
      unless ext == ".json" || ext == ".yaml" || ext == ".yml"
        fail!(EXIT_USAGE, "unsupported_extension",
              "unsupported extension (use .json, .yaml or .yml)", detail: ext)
      end
      ext
    end

    def self.read_config_text(path)
      text =
        begin
          File.read(path, Policy::DataSource::MAX_SOURCE_BYTES + 1)
        rescue SystemCallError => e
          fail!(EXIT_USAGE, "cannot_read_file",
                "cannot read " + path + ": " + e.class.name, detail: path)
        end
      text = "" if text.nil?
      if text.bytesize > Policy::DataSource::MAX_SOURCE_BYTES
        fail!(EXIT_CONFIG, "invalid_config",
              path + " exceeds the config byte bound",
              detail: Policy::DataSource::MAX_SOURCE_BYTES)
      end
      text
    end

    def self.load_snapshot_file(path)
      result = Adapters::SnapshotFile.read(path)
      raise_snapshot_failure!(result) unless result.ok?

      result.value
    end

    def self.raise_snapshot_failure!(result)
      case result.failure_code
      when "incompatible_protocol"
        fail!(EXIT_PROTOCOL, "incompatible_protocol",
              "snapshot declares an unsupported schema", detail: result.detail)
      when "source_unavailable"
        fail!(EXIT_SOURCE, "source_unavailable",
              "cannot read snapshot source: " + result.detail.to_s, detail: result.detail)
      when "input_too_large"
        fail!(EXIT_SOURCE, "input_too_large",
              "snapshot exceeds the input byte bound", detail: result.detail)
      else
        fail!(EXIT_SOURCE, "invalid_snapshot",
              "snapshot is not a valid dan.snapshot/v1", violations: result.detail)
      end
    end

    def self.load_record_file(path)
      bytes =
        begin
          File.open(path, "rb") { |io| io.read(MAX_RECORD_BYTES + 1) }
        rescue SystemCallError, IOError => e
          fail!(EXIT_RECORD, "cannot_read_record",
                "cannot read record " + path + ": " + e.class.name, detail: path)
        end
      bytes = "" if bytes.nil?
      if bytes.bytesize > MAX_RECORD_BYTES
        fail!(EXIT_RECORD, "input_too_large",
              "record " + path + " exceeds the input byte bound", detail: MAX_RECORD_BYTES)
      end
      data =
        begin
          Policy::DataSource.load_json(
            bytes, max_bytes: MAX_RECORD_BYTES, max_nodes: MAX_RECORD_JSON_NODES
          )
        rescue Schema::Error => e
          fail!(EXIT_RECORD, "invalid_record",
                "record " + path + " is not valid JSON", violations: e.violations)
        end
      check_protocol!(data, "dan.selection-record/v1", path)
      begin
        Domain::Loader.record(data)
      rescue Schema::Error => e
        fail!(EXIT_RECORD, "invalid_record",
              "record " + path + " is not a valid dan.selection-record/v1",
              violations: e.violations)
      end
    end

    def self.check_protocol!(data, expected, label)
      return unless data.is_a?(Hash) && data["schema"].is_a?(String) && data["schema"] != expected

      # The document-supplied schema value stays in the machine-readable
      # detail only; the message carries the caller-supplied path and a
      # stable phrase so file content is never echoed back.
      fail!(EXIT_PROTOCOL, "incompatible_protocol",
            label + " declares unsupported schema",
            detail: data["schema"])
    end

    # ---- scope and address resolution -------------------------------------

    def self.check_snapshot_scope!(snapshot, repos, repo_map)
      result = Adapters::SnapshotFile.check_scope(snapshot, repos, repo_map: repo_map)
      return if result.ok?

      case result.failure_code
      when "unresolvable_repo"
        fail!(EXIT_SOURCE, "unresolvable_repo",
              "authorized repository designator does not resolve in the snapshot",
              detail: result.detail)
      when "ambiguous_repo"
        fail!(EXIT_SOURCE, "ambiguous_repo",
              "authorized repository designator is ambiguous in the snapshot",
              detail: result.detail)
      else
        fail!(EXIT_SOURCE, "scope_mismatch",
              "snapshot scope does not match the authorized repositories",
              detail: result.detail)
      end
    end

    def self.load_repo_map(path)
      return nil if path.nil?

      result = Adapters::SnapshotFile.read_repo_map(path)
      unless result.ok?
        case result.failure_code
        when "source_unavailable"
          fail!(EXIT_SOURCE, "source_unavailable",
                "cannot read repository map: " + result.detail.to_s, detail: result.detail)
        when "input_too_large"
          fail!(EXIT_SOURCE, "input_too_large",
                "repository map exceeds the input byte bound", detail: result.detail)
        else
          fail!(EXIT_SOURCE, "invalid_repo_map",
                "repository map is not valid", violations: result.detail)
        end
      end
      result.value
    end

    def self.resolve_issue!(snapshot, address, repo_map)
      result = Adapters::SnapshotFile.resolve_issue(snapshot, address, repo_map: repo_map)
      return result.value if result.ok?

      case result.failure_code
      when "invalid_address"
        fail!(EXIT_USAGE, "invalid_issue_address",
              "invalid issue address " + address, detail: address)
      when "ambiguous_issue_address"
        fail!(EXIT_SOURCE, "ambiguous_issue_address",
              "issue address is ambiguous in the snapshot: " + address, detail: address)
      else
        fail!(EXIT_SOURCE, "unresolvable_issue_address",
              "issue address does not resolve in the snapshot: " + address, detail: address)
      end
    end

    # ---- rendering --------------------------------------------------------

    def self.explain_document(record, ref, mode)
      doc = record.to_h
      index = record.evaluations.index { |entry| entry.issue.identity == ref.identity }
      evaluation = index.nil? ? nil : doc["evaluations"][index]
      rank = record.candidates.index { |candidate| candidate.issue.identity == ref.identity }
      {
        "schema" => EXPLAIN_SCHEMA,
        "mode" => mode,
        "selection_digest" => record.digest,
        "snapshot" => {
          "digest" => record.snapshot.digest,
          "ref" => record.snapshot.ref
        },
        "policy" => {
          "profile" => record.policy.profile,
          "digest" => record.policy.digest,
          "origins" => {
            "filter" => Domain::Results.lower(record.policy.origins.filter),
            "priority" => Domain::Results.lower(record.policy.origins.priority)
          }
        },
        "issue" => evaluation && evaluation["issue"],
        "selected" => !rank.nil?,
        "rank" => rank.nil? ? nil : rank + 1,
        "evaluation" => evaluation
      }
    end

    SIDECAR_TEMP_ATTEMPTS = 16
    SIDECAR_TEMP_FLAGS = File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW | File::BINARY

    def self.write_sidecar!(opts, text)
      path = opts.sidecar
      tmp = nil
      io = nil
      begin
        tmp, io = create_sidecar_temp(path)
        io.write(text)
        io.close
        io = nil
        File.rename(tmp, path)
        tmp = nil
      rescue SystemCallError, IOError, EncodingError => e
        begin
          io.close if io && !io.closed?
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
        fail!(EXIT_IO, "sidecar_write_failed",
              "cannot write sidecar " + path + ": " + e.class.name, detail: path)
      end
    end

    # Exclusive creation of a random temp name in the sidecar directory:
    # a pre-existing file or attacker-planted symlink at the predictable
    # legacy path (or any guessed name) is never truncated or followed.
    def self.create_sidecar_temp(path, hex: nil)
      require "securerandom"
      dir = File.dirname(path)
      base = File.basename(path)
      token = hex || -> { SecureRandom.hex(8) }
      attempts = 0
      loop do
        candidate = File.join(
          dir, "." + base + ".tmp." + Process.pid.to_s + "." + token.call
        )
        begin
          io = File.open(candidate, SIDECAR_TEMP_FLAGS, 0o600)
          return [candidate, io]
        rescue Errno::EEXIST
          attempts += 1
          raise if attempts >= SIDECAR_TEMP_ATTEMPTS
        end
      end
    end

    # Conflict detection compares canonical file identity, not lexical
    # paths: a sidecar that resolves to the snapshot or config file
    # through a symlinked file, symlinked directory or hard link is a
    # usage error before any write.
    def self.guard_sidecar_path!(path, opts)
      targets = [opts.snapshot, opts.config, opts.repo_map].compact
      sidecar_canonical = canonical_path(path)
      targets.each do |target|
        conflict = canonical_path(target) == sidecar_canonical
        conflict = same_file?(path, target) unless conflict
        next unless conflict

        fail!(EXIT_USAGE, "sidecar_conflict",
              "sidecar path conflicts with an input path", detail: path)
      end
    end

    def self.canonical_path(path)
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

    def self.same_file?(a, b)
      File.identical?(a, b)
    rescue SystemCallError
      false
    end

    def self.emit_error(stderr, command, exit_code, code, message, detail: nil, violations: nil)
      error = { "code" => json_safe(code), "message" => json_safe(message) }
      error["detail"] = json_safe(detail) unless detail.nil?
      unless violations.nil?
        error["violations"] = violations.map { |v| violation_h(v) }
      end
      stderr.puts Schema::CanonicalJson.emit(
        "schema" => DIAGNOSTIC_SCHEMA,
        "command" => json_safe(command),
        "exit_code" => exit_code,
        "error" => error
      )
    end

    def self.valid_utf8?(value)
      return false unless value.is_a?(String) && value.encoding.ascii_compatible?

      value.dup.force_encoding(Encoding::UTF_8).valid_encoding?
    end

    # Canonical diagnostic label for the invoked command token: the
    # version/help aliases normalize to their command names, an unknown
    # but usable token is reported verbatim, and only a missing or
    # non-UTF-8 token falls back to the "dan" program label.
    def self.command_label(token)
      return "dan" unless token.is_a?(String) && valid_utf8?(token)

      case token
      when "--version", "-v" then "version"
      when "--help", "-h" then "help"
      else token
      end
    end

    # Machine streams carry canonical UTF-8 JSON bytes regardless of the
    # process default_external (for example -EUS-ASCII): otherwise a
    # non-ASCII record or diagnostic would raise EncodingError on write.
    def self.configure_output_stream(io)
      if io.respond_to?(:set_encoding)
        io.set_encoding(Encoding::UTF_8)
      elsif io.respond_to?(:binmode)
        io.binmode
      end
    rescue IOError, SystemCallError
      nil
    end

    def self.violation_h(v)
      if v.is_a?(Schema::Violation)
        {
          "path" => json_safe(v.path),
          "code" => json_safe(v.code),
          "detail" => json_safe(v.detail)
        }
      else
        { "path" => [], "code" => json_safe(v), "detail" => nil }
      end
    end

    def self.json_safe(value)
      case value
      when String
        utf8 = value.dup.force_encoding(Encoding::UTF_8)
        utf8.valid_encoding? ? utf8 : utf8.scrub("\uFFFD")
      when Integer, true, false, nil
        value
      when Float
        value.finite? ? value : nil
      when Symbol
        value.to_s
      when Array
        value.map { |item| json_safe(item) }
      when Hash
        out = {}
        value.each do |key, item|
          safe_key = json_safe(key)
          safe_key = safe_key.is_a?(String) ? safe_key : safe_key.class.name
          out[safe_key] = json_safe(item)
        end
        out
      else
        value.class.name
      end
    end

    # `dan version` and `dan help` take no arguments at all: any
    # additional token — option or positional — is a usage error under
    # the frozen grammar, never silently ignored success.
    def self.reject_extra_arguments!(args)
      args.each do |arg|
        if arg.is_a?(String) && arg.start_with?("-")
          raise Options::UsageError.new(:unknown_option, arg)
        end

        raise Options::UsageError.new(:unexpected_argument, arg.is_a?(String) ? arg : nil)
      end
    end

    def self.usage_line(command)
      case command
      when "select"
        "dan select --snapshot PATH --config PATH [options]"
      when "explain"
        "dan explain --issue OWNER/NAME#N (--snapshot PATH --config PATH | --record PATH) [options]"
      when "replay"
        "dan replay --record PATH"
      when "validate-config"
        "dan validate-config --config PATH"
      when "version"
        "dan version"
      when "help"
        "dan help"
      else
        "dan <command> [options]"
      end
    end

    def self.usage_message(command, code, detail)
      phrase =
        case code
        when :cannot_read_file
          "cannot read " + detail.to_s
        when :unsupported_extension
          "unsupported extension (use .json, .yaml or .yml)"
        when :invalid_repo
          "invalid repository " + detail.to_s
        when :duplicate_repo
          "duplicate repository " + detail.to_s
        when :too_many_repos
          "too many repositories (max " + detail.to_s + ")"
        when :invalid_max_candidates
          "invalid max-candidates " + detail.to_s
        when :unsupported_format
          "unsupported output encoding " + detail.to_s
        when :invalid_issue_address
          "invalid issue address " + detail.to_s
        when :conflicting_options
          "conflicting options " + detail.to_s
        when :unexpected_argument
          "unexpected argument " + detail.to_s
        when :unknown_option
          "unknown option " + detail.to_s
        when :missing_option_value
          "missing value for " + detail.to_s
        when :duplicate_option
          "duplicate option " + detail.to_s
        when :missing_required_option
          "missing required option " + detail.to_s
        when :invalid_encoding
          "argument is not valid UTF-8"
        else
          "usage error"
        end
      "Usage: " + usage_line(command) + ": " + phrase
    end

    def self.fail!(exit_code, code, message, detail: nil, violations: nil)
      raise CliError.new(exit_code, code, message, detail: detail, violations: violations)
    end
  end
end
