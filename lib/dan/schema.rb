# frozen_string_literal: true

require_relative "schema/validator"

module Dan
  # Registry for the frozen versioned JSON contracts under schemas/
  # (technical-spec sections 4, 7.1, 9). Schema documents are the
  # load-bearing public contract: loaders validate decoded input against
  # them before building domain values.
  module Schema
    FILES = {
      "dan.snapshot/v1" => "dan.snapshot.v1.schema.json",
      "dan.rule/v1" => "dan.rule.v1.schema.json",
      "dan.selection-record/v1" => "dan.selection-record.v1.schema.json",
      "dan.config/v1" => "dan.config.v1.schema.json",
      "dan.selector-policy/v1" => "dan.selector-policy.v1.schema.json",
      "taisan.selector-protocol/v1" => "taisan.selector-protocol.v1.schema.json"
    }.freeze

    # Resolves the schema directory without relying on the process cwd.
    # A packaged native artifact ships `schemas/` next to (or one level up
    # from) the executable; source checkouts and test runners fall back to
    # the repository's schemas directory. Explicit/symlinked executable
    # paths resolve through realpath, and bare command names are looked up
    # only in absolute PATH entries; bare `-e` or PATH-style `dan` names
    # therefore never expand into cwd-relative candidates. A candidate only
    # counts when the complete frozen schema set is present, so a partial
    # directory can never silently satisfy lookups.
    def self.configure_executable(program_name:, search_path:)
      @configured_program_name = program_name
      @configured_search_path = search_path
    end

    def self.schema_root(program_name: nil, source_dir: __dir__, search_path: nil)
      program_name = @configured_program_name if program_name.nil?
      program_name = $PROGRAM_NAME if program_name.nil?
      search_path = @configured_search_path if search_path.nil?
      candidates = []
      executable_paths(program_name, search_path).each do |exe_path|
        resolved = begin
          File.realpath(exe_path)
        rescue SystemCallError
          File.expand_path(exe_path)
        end
        exe_dir = File.dirname(resolved)
        candidates << File.join(exe_dir, "schemas")
        candidates << File.expand_path("../schemas", exe_dir)
        if resolved != File.expand_path(exe_path)
          invoked_dir = File.dirname(File.expand_path(exe_path))
          candidates << File.join(invoked_dir, "schemas")
        end
      end
      candidates << File.expand_path("../../schemas", source_dir)
      candidates.find { |dir| complete_schema_dir?(dir) } || candidates.last
    end

    def self.executable_paths(program_name, search_path)
      return [] unless program_name.is_a?(String) && !program_name.empty?

      return [program_name] if program_name.include?(File::SEPARATOR)

      if search_path.is_a?(String)
        search_path.split(File::PATH_SEPARATOR).each do |dir|
          next unless dir.start_with?(File::SEPARATOR)

          candidate = File.join(dir, program_name)
          return [candidate] if File.file?(candidate) && File.executable?(candidate)
        end
      end
      []
    end
    private_class_method :executable_paths

    def self.complete_schema_dir?(dir)
      FILES.values.all? { |name| File.file?(File.join(dir, name)) }
    end
    private_class_method :complete_schema_dir?

    def self.complete_schema_dir?(dir)
      FILES.values.all? { |name| File.file?(File.join(dir, name)) }
    end
    private_class_method :complete_schema_dir?

    # Reads and parses a frozen schema document. Raises Schema::Error when
    # the id is unknown or the file cannot be read or parsed.
    def self.document(schema_id)
      name = FILES.fetch(schema_id) do
        raise Error.new(Violation.new(path: ["$"], code: "unrecognized schema id", detail: schema_id))
      end
      require "json"
      path = File.join(schema_root, name)
      # Frozen schema documents are UTF-8 regardless of the process
      # default_external (for example -EUS-ASCII); read them as UTF-8 so
      # validation never depends on the locale.
      JSON.parse(File.read(path, encoding: Encoding::UTF_8))
    rescue Errno::ENOENT, JSON::ParserError, EncodingError => e
      raise Error.new(Violation.new(path: ["$"], code: "schema unreadable", detail: e.message))
    end

    def self.validator_for(schema_id)
      Validator.new(document(schema_id)) { |ref_id| document(ref_id) }
    end

    # Returns an array of Schema::Violation objects; empty means the
    # document is structurally valid.
    def self.check(schema_id, data)
      validator_for(schema_id).errors_for(data)
    end

    # Raises Schema::Error listing every violation when invalid.
    def self.assert_valid!(schema_id, data)
      violations = check(schema_id, data)
      return if violations.empty?

      raise Error.new(violations, schema_id)
    end

    # Validates a document fragment against any resolvable reference —
    # "dan.config/v1#/$defs/condition" — used for invocation-supplied
    # values that reuse a $defs sub-schema rather than a whole document.
    def self.check_ref(ref, data)
      Validator.new({ "$ref" => ref }) { |ref_id| document(ref_id) }.errors_for(data)
    end

    def self.assert_ref!(ref, data)
      violations = check_ref(ref, data)
      return if violations.empty?

      raise Error.new(violations, ref)
    end
  end
end
