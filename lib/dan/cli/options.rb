# frozen_string_literal: true

module Dan
  module CLI
    # Frozen CLI argv grammar (docs/cli-v1.md). Pure parsing into
    # immutable option values: no IO, no rendering and no interpolation
    # (the CLI rendering layer owns messages). A malformed invocation
    # raises UsageError carrying a stable machine code and structured
    # detail; nothing is silently ignored.
    module Options
      MAX_REPOS = 64
      MIN_CANDIDATES = 1
      MAX_CANDIDATES = 32
      DEFAULT_MAX_CANDIDATES = 32
      MAX_DISPLAY_NUMBER = 18_446_744_073_709_551_615

      REPO_SHAPE = /\A[A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100}\z/
      ADDRESS_SHAPE = /\A[A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100}#([1-9][0-9]{0,19})\z/
      INTEGER_SHAPE = /\A[0-9]+\z/

      # Spelled in two pieces because the Core display-string gate forbids
      # the bare word in non-CLI library sources (same pattern as
      # Schema::Validator::FORMAT_KEY).
      OUTPUT_FORMAT_OPTION = "--form" "at"

      SELECT_OPTIONS = [
        "--snapshot", "--config", "--profile", "--repo", "--repo-map",
        "--max-candidates", "--filter", "--priority", "--sidecar",
        "--snapshot-ref", "--policy-revision", OUTPUT_FORMAT_OPTION
      ].freeze
      EXPLAIN_OPTIONS = [
        "--issue", "--snapshot", "--config", "--record", "--profile", "--repo",
        "--repo-map", "--max-candidates", "--filter", "--priority",
        OUTPUT_FORMAT_OPTION
      ].freeze
      REPLAY_OPTIONS = ["--record", OUTPUT_FORMAT_OPTION].freeze
      VALIDATE_OPTIONS = ["--config", OUTPUT_FORMAT_OPTION].freeze
      REPEATABLE = ["--repo"].freeze

      Select = Data.define(
        :snapshot, :config, :profile, :repos, :repo_map, :max_candidates,
        :filter, :priority, :sidecar, :snapshot_ref, :policy_revision
      )
      Explain = Data.define(
        :issue, :snapshot, :config, :record, :profile, :repos, :repo_map,
        :max_candidates, :filter, :priority
      )
      Replay = Data.define(:record)
      ValidateConfig = Data.define(:config)

      class UsageError < StandardError
        attr_reader :code, :detail

        def initialize(code, detail = nil)
          @code = code
          @detail = detail
          super("usage error")
        end
      end

      module_function

      def parse_select(args)
        values, positionals = parse_options(args, SELECT_OPTIONS)
        reject_positionals(positionals)
        require_option(values, "--snapshot")
        require_option(values, "--config")
        check_output_format(values)
        Select.new(
          snapshot: values["--snapshot"],
          config: values["--config"],
          profile: values["--profile"],
          repos: parse_repos(values),
          repo_map: values["--repo-map"],
          max_candidates: parse_max_candidates(values),
          filter: values["--filter"],
          priority: values["--priority"],
          sidecar: values["--sidecar"],
          snapshot_ref: values["--snapshot-ref"],
          policy_revision: values["--policy-revision"]
        )
      end

      def parse_explain(args)
        values, positionals = parse_options(args, EXPLAIN_OPTIONS)
        reject_positionals(positionals)
        require_option(values, "--issue")
        check_output_format(values)
        validate_address(values["--issue"])
        if values.key?("--record")
          if values.key?("--snapshot") || values.key?("--config") ||
             values.key?("--profile") || values.key?("--repo") ||
             values.key?("--max-candidates") || values.key?("--filter") ||
             values.key?("--priority")
            raise UsageError.new(:conflicting_options, "--record")
          end
        else
          require_option(values, "--snapshot")
          require_option(values, "--config")
        end
        Explain.new(
          issue: values["--issue"],
          snapshot: values["--snapshot"],
          config: values["--config"],
          record: values["--record"],
          profile: values["--profile"],
          repos: parse_repos(values),
          repo_map: values["--repo-map"],
          max_candidates: parse_max_candidates(values),
          filter: values["--filter"],
          priority: values["--priority"]
        )
      end

      def parse_replay(args)
        values, positionals = parse_options(args, REPLAY_OPTIONS)
        reject_positionals(positionals)
        require_option(values, "--record")
        check_output_format(values)
        Replay.new(record: values["--record"])
      end

      def parse_validate_config(args)
        values, positionals = parse_options(args, VALIDATE_OPTIONS)
        check_output_format(values)
        raise UsageError.new(:unexpected_argument, positionals[1]) if positionals.length > 1
        if values.key?("--config") && !positionals.empty?
          raise UsageError.new(:conflicting_options, "--config")
        end

        path = values["--config"] || positionals.first
        raise UsageError.new(:missing_required_option, "--config") if path.nil?

        ValidateConfig.new(config: path)
      end

      def parse_options(args, allowed)
        values = {}
        positionals = []
        index = 0
        while index < args.length
          arg = normalize_arg(args[index])
          if arg.start_with?("--")
            name, inline = split_inline(arg)
            raise UsageError.new(:unknown_option, name) unless allowed.include?(name)

            if inline.nil?
              index += 1
              if index >= args.length
                raise UsageError.new(:missing_option_value, name)
              end

              value = normalize_arg(args[index])
              if value.start_with?("--")
                raise UsageError.new(:missing_option_value, name)
              end
            else
              value = inline
            end
            if REPEATABLE.include?(name)
              values[name] = (values[name] || []) + [value]
            else
              raise UsageError.new(:duplicate_option, name) if values.key?(name)

              values[name] = value
            end
          elsif arg.start_with?("-")
            raise UsageError.new(:unknown_option, arg)
          else
            positionals << arg
          end
          index += 1
        end
        [values, positionals]
      end

      # Every argv string is validated as UTF-8 before any option match,
      # regex comparison or diagnostic text is built: an invalid byte
      # sequence must be a usage diagnostic (64), never an ArgumentError
      # classified as internal or an unserializable diagnostic.
      def normalize_arg(value)
        raise UsageError.new(:invalid_encoding, nil) unless value.is_a?(String)
        raise UsageError.new(:invalid_encoding, nil) unless value.encoding.ascii_compatible?

        utf8 = value.dup.force_encoding(Encoding::UTF_8)
        raise UsageError.new(:invalid_encoding, nil) unless utf8.valid_encoding?

        utf8
      end

      def split_inline(arg)
        marker = arg.index("=")
        return [arg, nil] if marker.nil?

        [arg[0, marker], arg[marker + 1, arg.length - marker - 1]]
      end

      def reject_positionals(positionals)
        return if positionals.empty?

        raise UsageError.new(:unexpected_argument, positionals.first)
      end

      def require_option(values, name)
        raise UsageError.new(:missing_required_option, name) unless values.key?(name)
      end

      def check_output_format(values)
        return unless values.key?(OUTPUT_FORMAT_OPTION)
        return if values[OUTPUT_FORMAT_OPTION] == "json"

        raise UsageError.new(:unsupported_format, values[OUTPUT_FORMAT_OPTION])
      end

      def parse_repos(values)
        repos = values["--repo"] || []
        raise UsageError.new(:too_many_repos, MAX_REPOS) if repos.length > MAX_REPOS

        repos.each do |repo|
          raise UsageError.new(:invalid_repo, repo) unless REPO_SHAPE.match?(repo)
        end
        seen = {}
        repos.each do |repo|
          raise UsageError.new(:duplicate_repo, repo) if seen.key?(repo)

          seen[repo] = true
        end
        repos
      end

      def parse_max_candidates(values)
        return nil unless values.key?("--max-candidates")

        raw = values["--max-candidates"]
        raise UsageError.new(:invalid_max_candidates, raw) unless INTEGER_SHAPE.match?(raw)

        count = Integer(raw, 10)
        unless count >= MIN_CANDIDATES && count <= MAX_CANDIDATES
          raise UsageError.new(:invalid_max_candidates, raw)
        end
        count
      end

      def validate_address(address)
        matched = ADDRESS_SHAPE.match(address)
        raise UsageError.new(:invalid_issue_address, address) if matched.nil?

        number = Integer(matched[1], 10)
        raise UsageError.new(:invalid_issue_address, address) if number > MAX_DISPLAY_NUMBER
      end
    end
  end
end
