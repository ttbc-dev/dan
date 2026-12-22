# frozen_string_literal: true

require_relative "schema/validator"

module Dan
  # Registry for the frozen versioned JSON contracts under schemas/
  # (technical-spec sections 4, 7.1, 9). Schema documents are the
  # load-bearing public contract: loaders validate decoded input against
  # them before building domain values.
  module Schema
    ROOT = File.expand_path("../../schemas", __dir__)

    FILES = {
      "dan.snapshot/v1" => "dan.snapshot.v1.schema.json",
      "dan.rule/v1" => "dan.rule.v1.schema.json",
      "dan.selection-record/v1" => "dan.selection-record.v1.schema.json",
      "dan.config/v1" => "dan.config.v1.schema.json",
      "dan.selector-policy/v1" => "dan.selector-policy.v1.schema.json",
      "taisan.selector-protocol/v1" => "taisan.selector-protocol.v1.schema.json"
    }.freeze

    # Reads and parses a frozen schema document. Raises Schema::Error when
    # the id is unknown or the file cannot be read or parsed.
    def self.document(schema_id)
      name = FILES.fetch(schema_id) do
        raise Error.new(Violation.new(path: ["$"], code: "unrecognized schema id", detail: schema_id))
      end
      require "json"
      path = File.join(ROOT, name)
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
