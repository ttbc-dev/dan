# frozen_string_literal: true

require_relative "../../dan"
require_relative "../../dan/schema/canonical_json"

module Dan
  module Adapters
    # Optional ruby-mcp stdio consumer adapter (technical-spec section 11,
    # D-02). This module is not loaded by `require "dan"` and never requires
    # ruby-mcp itself: the dan-mcp entry point loads the pinned ruby-mcp
    # library first, then builds the server from these tool declarations.
    # Every tool is read-only and reuses the frozen CLI/Core loaders and
    # Selection::Service; no selection or ranking logic is reimplemented.
    module MCP
      ERROR_SCHEMA = "dan.mcp-error/v1"
      SERVER_NAME = "dan-mcp"
      INSTRUCTIONS = "Read-only Dan work selection tools (select, explain, validate_config)."
      PATH_SCHEMA = {
        "type" => "string",
        "minLength" => 1,
        "maxLength" => 4096
      }.freeze
      ID_SCHEMA = {
        "type" => "string",
        "minLength" => 1,
        "maxLength" => 512
      }.freeze
      REPOSITORIES_SCHEMA = {
        "type" => "array",
        "items" => {
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 512
        },
        "minItems" => 1,
        "maxItems" => 64
      }.freeze
      MAX_CANDIDATES_SCHEMA = {
        "type" => "integer",
        "minimum" => 1,
        "maximum" => 32
      }.freeze
      OVERRIDE_SCHEMA = { "type" => "object" }.freeze

      SELECT_METADATA = {
        "name" => "dan.select",
        "description" => "Run deterministic read-only work selection over a retained dan.snapshot/v1 and dan.config/v1. Returns the dan.selection-record/v1 evidence document; raw snapshot payload is omitted unless include_snapshot is true.",
        "inputSchema" => {
          "type" => "object",
          "properties" => {
            "snapshot_path" => PATH_SCHEMA,
            "config_path" => PATH_SCHEMA,
            "profile" => ID_SCHEMA,
            "repositories" => REPOSITORIES_SCHEMA,
            "repo_map_path" => PATH_SCHEMA,
            "max_candidates" => MAX_CANDIDATES_SCHEMA,
            "filter" => OVERRIDE_SCHEMA,
            "priority" => OVERRIDE_SCHEMA,
            "snapshot_ref" => ID_SCHEMA,
            "policy_revision" => ID_SCHEMA,
            "include_snapshot" => { "type" => "boolean" }
          },
          "required" => ["snapshot_path", "config_path"],
          "additionalProperties" => false
        }
      }.freeze

      EXPLAIN_METADATA = {
        "name" => "dan.explain",
        "description" => "Explain one issue's selection evidence from a snapshot/config invocation (snapshot mode) or from a retained dan.selection-record/v1 with inline snapshot payload (record mode).",
        "inputSchema" => {
          "type" => "object",
          "properties" => {
            "issue" => ID_SCHEMA,
            "snapshot_path" => PATH_SCHEMA,
            "config_path" => PATH_SCHEMA,
            "record_path" => PATH_SCHEMA,
            "profile" => ID_SCHEMA,
            "repositories" => REPOSITORIES_SCHEMA,
            "repo_map_path" => PATH_SCHEMA,
            "max_candidates" => MAX_CANDIDATES_SCHEMA,
            "filter" => OVERRIDE_SCHEMA,
            "priority" => OVERRIDE_SCHEMA
          },
          "required" => ["issue"],
          "additionalProperties" => false
        }
      }.freeze

      VALIDATE_CONFIG_METADATA = {
        "name" => "dan.validate_config",
        "description" => "Validate one dan.config/v1 JSON or YAML file with the frozen strict loader and return a validation document without echoing the configuration contents.",
        "inputSchema" => {
          "type" => "object",
          "properties" => {
            "config_path" => PATH_SCHEMA
          },
          "required" => ["config_path"],
          "additionalProperties" => false
        }
      }.freeze

      TOOLS = [
        { "name" => "dan.select", "metadata" => SELECT_METADATA },
        { "name" => "dan.explain", "metadata" => EXPLAIN_METADATA },
        { "name" => "dan.validate_config", "metadata" => VALIDATE_CONFIG_METADATA }
      ].freeze

      # Handler with the fixed call(arguments) consumer interface required
      # by ruby-mcp. It knows nothing about protocol/transport internals.
      class ToolHandler
        def initialize(tool_name)
          @tool_name = tool_name
          freeze
        end

        def call(arguments)
          MCP.invoke(@tool_name, arguments)
        end
      end

      module_function

      def build_server
        server = ::RubyMCP::Server.new(
          server_info: { "name" => SERVER_NAME, "version" => Dan::VERSION },
          instructions: INSTRUCTIONS
        )
        TOOLS.each do |tool|
          server.register(tool["metadata"], ToolHandler.new(tool["name"]))
        end
        server.seal
        server
      end

      def invoke(tool_name, arguments)
        args = arguments.is_a?(Hash) ? arguments : {}
        doc = dispatch(tool_name, args)
        success_result(doc)
      rescue Dan::CLI::Options::UsageError => e
        failure_result(error_document(
          Dan::CLI.json_safe(e.code),
          Dan::CLI::EXIT_USAGE,
          Dan::CLI.usage_message(command_for(tool_name), e.code, e.detail),
          detail: e.detail
        ))
      rescue Dan::CLI::CliError => e
        failure_result(error_document(
          e.code, e.exit_code, e.message,
          detail: e.detail, violations: e.violations
        ))
      rescue StandardError
        failure_result(error_document(
          "internal_error", Dan::CLI::EXIT_INTERNAL, "internal error"
        ))
      end

      def dispatch(tool_name, args)
        case tool_name
        when "dan.select"
          select_document(args)
        when "dan.explain"
          explain_document_for_args(args)
        when "dan.validate_config"
          validate_config_document(args)
        else
          raise ArgumentError, "unknown dan-mcp tool"
        end
      end

      def command_for(tool_name)
        case tool_name
        when "dan.select"
          "select"
        when "dan.explain"
          "explain"
        when "dan.validate_config"
          "validate-config"
        else
          "dan"
        end
      end

      def select_document(args)
        include_snapshot = args["include_snapshot"] == true
        opts = Dan::CLI::Options.parse_select(select_argv(args))
        config_data, config_decoded = Dan::CLI.load_config_file(opts.config)
        snapshot = Dan::CLI.load_snapshot_file(opts.snapshot)
        repo_map = Dan::CLI.load_repo_map(opts.repo_map)
        Dan::CLI.check_snapshot_scope!(snapshot, opts.repos, repo_map)
        ref = opts.snapshot_ref
        ref = "sha256:" + snapshot.digest if ref.nil?
        record = Dan::CLI.run_selection(
          snapshot: snapshot, config_data: config_data,
          config_decoded: config_decoded, profile: opts.profile,
          max_candidates: opts.max_candidates, filter: opts.filter,
          priority: opts.priority, snapshot_ref: ref,
          policy_revision: opts.policy_revision,
          retain_snapshot: include_snapshot
        )
        record.to_h
      end

      def explain_document_for_args(args)
        opts = Dan::CLI::Options.parse_explain(explain_argv(args))
        repo_map = Dan::CLI.load_repo_map(opts.repo_map)
        if opts.record.nil?
          config_data, config_decoded = Dan::CLI.load_config_file(opts.config)
          snapshot = Dan::CLI.load_snapshot_file(opts.snapshot)
          Dan::CLI.check_snapshot_scope!(snapshot, opts.repos, repo_map)
          ref = Dan::CLI.resolve_issue!(snapshot, opts.issue, repo_map)
          record = Dan::CLI.run_selection(
            snapshot: snapshot, config_data: config_data,
            config_decoded: config_decoded, profile: opts.profile,
            max_candidates: opts.max_candidates, filter: opts.filter,
            priority: opts.priority,
            snapshot_ref: "sha256:" + snapshot.digest,
            retain_snapshot: false
          )
          Dan::CLI.explain_document(record, ref, "snapshot")
        else
          record = Dan::CLI.load_record_file(opts.record)
          snapshot = record.snapshot.payload
          if snapshot.nil?
            raise Dan::CLI::CliError.new(
              Dan::CLI::EXIT_RECORD, "retained_snapshot_missing",
              "explain from a record requires the retained snapshot payload"
            )
          end
          ref = Dan::CLI.resolve_issue!(snapshot, opts.issue, repo_map)
          Dan::CLI.explain_document(record, ref, "record")
        end
      end

      def validate_config_document(args)
        opts = Dan::CLI::Options.parse_validate_config(validate_argv(args))
        Dan::CLI.load_config_file(opts.config)
        {
          "schema" => Dan::CLI::VALIDATE_SCHEMA,
          "valid" => true,
          "path" => opts.config,
          "message" => opts.config + ": valid dan.config/v1"
        }
      end

      # Build the frozen CLI argv from typed MCP arguments. Options parsing
      # then applies exactly the frozen CLI grammar and bounds (duplicates,
      # repository designators, max_candidates, override JSON, conflicts).
      def select_argv(args)
        argv = []
        append_string_option(argv, args, "snapshot_path", "--snapshot")
        append_string_option(argv, args, "config_path", "--config")
        append_string_option(argv, args, "profile", "--profile")
        append_repositories_option(argv, args)
        append_string_option(argv, args, "repo_map_path", "--repo-map")
        append_count_option(argv, args, "max_candidates", "--max-candidates")
        append_override_option(argv, args, "filter", "--filter")
        append_override_option(argv, args, "priority", "--priority")
        append_string_option(argv, args, "snapshot_ref", "--snapshot-ref")
        append_string_option(argv, args, "policy_revision", "--policy-revision")
        argv
      end

      def explain_argv(args)
        argv = []
        append_string_option(argv, args, "issue", "--issue")
        append_string_option(argv, args, "snapshot_path", "--snapshot")
        append_string_option(argv, args, "config_path", "--config")
        append_string_option(argv, args, "record_path", "--record")
        append_string_option(argv, args, "profile", "--profile")
        append_repositories_option(argv, args)
        append_string_option(argv, args, "repo_map_path", "--repo-map")
        append_count_option(argv, args, "max_candidates", "--max-candidates")
        append_override_option(argv, args, "filter", "--filter")
        append_override_option(argv, args, "priority", "--priority")
        argv
      end

      def validate_argv(args)
        argv = []
        append_string_option(argv, args, "config_path", "--config")
        argv
      end

      def append_string_option(argv, args, key, flag)
        value = args[key]
        return if value.nil?

        argv << (flag + "=" + value)
      end

      def append_repositories_option(argv, args)
        return unless args.key?("repositories")

        values = args["repositories"]
        # Fail closed on malformed types: a silently-dropped restriction
        # would widen selection scope to the whole snapshot. An explicit
        # null is a present key, not omission, and must be rejected too.
        # ruby-mcp inputSchema validation normally rejects these before the
        # handler runs; this boundary holds for direct invoke/ToolHandler
        # calls.
        unless values.is_a?(Array)
          raise Dan::CLI::Options::UsageError.new(:invalid_repo, values.class.name)
        end
        raise Dan::CLI::Options::UsageError.new(:invalid_repo, "[]") if values.empty?

        values.each do |value|
          unless value.is_a?(String)
            raise Dan::CLI::Options::UsageError.new(:invalid_repo, value.class.name)
          end

          argv << ("--repo=" + value)
        end
      end

      def append_count_option(argv, args, key, flag)
        value = args[key]
        return if value.nil?

        argv << (flag + "=" + Dan::Schema::CanonicalJson.emit(value))
      end

      def append_override_option(argv, args, key, flag)
        value = args[key]
        return if value.nil?

        argv << (flag + "=" + Dan::Schema::CanonicalJson.emit(value))
      end

      def success_result(document)
        text = Dan::Schema::CanonicalJson.emit(document)
        {
          "content" => [{ "type" => "text", "text" => text }],
          "structuredContent" => document
        }
      end

      def failure_result(document)
        text = Dan::Schema::CanonicalJson.emit(document)
        {
          "content" => [{ "type" => "text", "text" => text }],
          "structuredContent" => document,
          "isError" => true
        }
      end

      def error_document(code, exit_code, message, detail: nil, violations: nil)
        safe_code = Dan::CLI.json_safe(code)
        error = {
          "code" => safe_code,
          "message" => Dan::CLI.json_safe(message)
        }
        # File-derived text (config/snapshot/record schema strings, loader
        # detail values) must never escape the envelope. Detail is retained
        # only when it is a bounded scalar for every error code; message
        # text is frozen at the CLI sources to stable phrases plus
        # caller-supplied paths.
        safe_detail = safe_config_detail(detail)
        error["detail"] = Dan::CLI.json_safe(safe_detail) unless safe_detail.nil?
        unless violations.nil?
          error["violations"] = violations.map { |v| sanitized_violation_h(v) }
        end
        {
          "schema" => ERROR_SCHEMA,
          "exit_code" => exit_code,
          "error" => error
        }
      end

      # Invalid-configuration diagnostics and every other error code must
      # not echo configuration or snapshot/record content. Only the
      # top-level scalar bound (never loader or document text) is retained
      # as detail.
      def safe_config_detail(detail)
        return detail if detail.is_a?(Integer) || detail == true || detail == false

        nil
      end

      # Schema violations carry loader/config-derived strings in path
      # segments and detail values (unknown keys, duplicate mapping keys,
      # rule types/ids). Keep only schema-vocabulary path segments and
      # stable codes, dropping detail so no configuration text escapes.
      def sanitized_violation_h(violation)
        if violation.is_a?(Schema::Violation)
          {
            "path" => sanitized_violation_path(violation.path),
            "code" => Dan::CLI.json_safe(violation.code),
            "detail" => nil
          }
        else
          { "path" => [], "code" => Dan::CLI.json_safe(violation), "detail" => nil }
        end
      end

      def sanitized_violation_path(path)
        segments = []
        Array(path).each do |segment|
          if segment.is_a?(Integer) || segment == "$"
            segments << segment
          elsif segment.is_a?(String) && schema_property_names.key?(segment)
            segments << segment
          else
            break
          end
        end
        segments
      end

      def schema_property_names
        @schema_property_names ||= begin
          names = {}
          Dan::Schema::FILES.each_key do |schema_id|
            collect_property_names(Dan::Schema.document(schema_id), names)
          end
          names.freeze
        end
      end

      def collect_property_names(node, names)
        case node
        when Hash
          properties = node["properties"]
          properties.each_key { |key| names[key] = true } if properties.is_a?(Hash)
          node.each_value { |value| collect_property_names(value, names) }
        when Array
          node.each { |value| collect_property_names(value, names) }
        end
      end
    end
  end
end
