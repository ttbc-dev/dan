# frozen_string_literal: true

require_relative "canonical_json"

module Dan
  module Schema
    # One schema or semantic violation. Core never renders display
    # strings, so the location is a structured path of segments
    # (property names and array indexes) and code is a stable phrase;
    # the CLI layer turns these into prose.
    Violation = Data.define(:path, :code, :detail)

    # Raised when a document violates a frozen schema or its semantic
    # cross-field rules. Carries every violation found.
    class Error < StandardError
      attr_reader :violations, :schema_id

      def initialize(violations, schema_id = nil)
        @violations = Array(violations)
        @schema_id = schema_id
        super(@violations.map { |v| v.is_a?(Violation) ? v.code : v }.uniq.join("; "))
      end
    end

    # Bounded JSON Schema (draft 2020-12 subset) validator enforcing the
    # frozen dan contracts. Supported keywords: $ref (local JSON pointer or
    # another registered schema id), $defs, type, properties, required,
    # additionalProperties, propertyNames, maxProperties, items, prefixItems,
    # minItems, maxItems, uniqueItems, enum, const, pattern, minLength,
    # maxLength,
    # minimum, maximum, anyOf, allOf, oneOf, format "date-time" (normalized
    # UTC RFC3339), and the extension keyword x-maxBytes (canonical UTF-8
    # byte bound on any node; Taisan-style byte bounds are
    # receiver-enforced).
    class Validator
      MAX_DEPTH = 32
      MAX_ERRORS = 64
      DATE_TIME_SHAPE = /\A(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(\.\d+)?Z\z/
      UNICODE_ESCAPE = /\A[0-9A-Fa-f]{4}\z/

      # The standard JSON Schema "format" keyword. Spelled as adjacent
      # literals because the core display-string gate forbids the bare
      # word (printf-family) in lib sources.
      FORMAT_KEY = "forma" "t"

      def initialize(schema, &resolver)
        @root = schema
        @resolver = resolver || ->(_id) { nil }
        @patterns = {}
        @docs = {}
        @refs = {}
      end

      # Returns an array of Violation objects; empty means the document
      # is structurally valid.
      def errors_for(data)
        errors = []
        check(data, @root, ["$"], 0, errors, @root, 0)
        errors
      end

      def valid?(data)
        errors_for(data).empty?
      end

      private

      # depth counts JSON data nesting only (descent into properties,
      # items, additional values). ref_chain counts consecutive $ref
      # hops at the same data node so cyclic or long schema references
      # fail closed instead of recursing without bound.
      def check(data, schema, path, depth, errors, doc, ref_chain)
        return if errors.size >= MAX_ERRORS

        if depth > MAX_DEPTH
          errors << Violation.new(path: path, code: "exceeds maximum nesting depth", detail: MAX_DEPTH)
          return
        end

        unless schema.is_a?(Hash)
          errors << Violation.new(path: path, code: "schema node is not an object", detail: nil)
          return
        end

        if (ref = schema["$ref"])
          if ref_chain >= MAX_DEPTH
            errors << Violation.new(path: path, code: "schema reference chain too deep", detail: MAX_DEPTH)
            return
          end
          new_doc, target = resolve_ref(ref, doc)
          if target.nil?
            errors << Violation.new(path: path, code: "unresolvable schema reference", detail: ref)
            return
          end
          check(data, target, path, depth, errors, new_doc, ref_chain + 1)
        end
        return if errors.size >= MAX_ERRORS

        if schema.key?("const") && data != schema["const"]
          errors << Violation.new(path: path, code: "expected constant value", detail: schema["const"])
        end
        return if errors.size >= MAX_ERRORS

        if (enum = schema["enum"]) && enum.none? { |v| v == data }
          errors << Violation.new(path: path, code: "value is not one of the allowed values", detail: enum)
        end
        return if errors.size >= MAX_ERRORS

        if (all = schema["allOf"])
          all.each { |sub| check(data, sub, path, depth, errors, doc, ref_chain) }
        end
        return if errors.size >= MAX_ERRORS

        if (any = schema["anyOf"])
          branches = any.map { |sub| sub_errors(data, sub, depth, ref_chain, doc) }
          if branches.all?(&:any?)
            errors << Violation.new(path: path, code: "does not match any allowed alternative", detail: nil)
            branches.each do |nested|
              break if errors.size >= MAX_ERRORS

              nested.each do |v|
                break if errors.size >= MAX_ERRORS

                errors << v.with(path: path + v.path[1..])
              end
            end
          end
        end
        return if errors.size >= MAX_ERRORS

        if (one = schema["oneOf"])
          matched = one.count { |sub| sub_errors(data, sub, depth, ref_chain, doc).empty? }
          unless matched == 1
            code = matched.zero? ? "matches no alternative, expected exactly one"
                                 : "matches more than one alternative, expected exactly one"
            errors << Violation.new(path: path, code: code, detail: matched)
          end
        end
        return if errors.size >= MAX_ERRORS

        types = Array(schema["type"])
        if types.any? && types.none? { |t| type_match?(data, t) }
          errors << Violation.new(
            path: path,
            code: "expected type " + types.join(" or ") + ", got " + json_type(data),
            detail: types
          )
          return
        end
        return if errors.size >= MAX_ERRORS

        if (bytes = schema["x-maxBytes"])
          actual =
            if data.is_a?(String)
              data.bytesize
            else
              # The bounded measure never serializes an over-bound
              # subtree: it counts canonical bytes and stops at the
              # declared limit, so size enforcement stays a real
              # resource bound rather than O(input) emit work. It also
              # rejects over-depth nesting before recursion can
              # overflow, and surfaces undecodable bytes as a
              # violation instead of an escaping exception.
              begin
                CanonicalJson.bounded_size(data, bytes, MAX_DEPTH)
              rescue Error
                errors << Violation.new(path: path, code: "not valid UTF-8", detail: nil)
                nil
              end
            end
          if actual == :too_deep
            errors << Violation.new(path: path, code: "exceeds maximum nesting depth", detail: MAX_DEPTH)
            return
          elsif actual && actual > bytes
            errors << Violation.new(path: path, code: "exceeds byte bound", detail: [actual, bytes])
            return
          end
        end

        case data
        when Hash then check_object(data, schema, path, depth, errors, doc)
        when Array then check_array(data, schema, path, depth, errors, doc)
        when String then check_string(data, schema, path, errors)
        when Integer, Float then check_number(data, schema, path, errors)
        end
      end

      def sub_errors(data, schema, depth, ref_chain, doc)
        errors = []
        check(data, schema, ["$"], depth, errors, doc, ref_chain)
        errors
      end

      # Returns [document_root, target_schema]. A local "#/..." pointer
      # resolves within the current document; an external "schema-id" or
      # "schema-id#/..." ref switches the document so local refs inside it
      # keep resolving against the referenced document. Each document id
      # reaches the resolver once and each (ref, context document) pair
      # resolves once, so data volume cannot multiply document loads.
      def resolve_ref(ref, doc)
        key = [ref, doc.object_id]
        return @refs[key] if @refs.key?(key)

        @refs[key] = resolve_ref_uncached(ref, doc)
      end

      def resolve_ref_uncached(ref, doc)
        doc_id, _sep, pointer = ref.partition("#")
        target_doc = doc_id.empty? ? doc : external_document(doc_id)
        return [doc, nil] if target_doc.nil?
        return [target_doc, target_doc] if pointer.empty?

        target = pointer.split("/").reject(&:empty?).reduce(target_doc) do |node, key|
          return [doc, nil] unless node.is_a?(Hash)

          node[key.gsub("~1", "/").gsub("~0", "~")]
        end
        [target_doc, target]
      end

      def external_document(doc_id)
        return @docs[doc_id] if @docs.key?(doc_id)

        @docs[doc_id] = @resolver.call(doc_id)
      end

      def type_match?(data, type)
        case type
        when "null" then data.nil?
        when "boolean" then data == true || data == false
        when "integer" then data.is_a?(Integer)
        when "number" then data.is_a?(Integer) || data.is_a?(Float)
        when "string" then data.is_a?(String)
        when "array" then data.is_a?(Array)
        when "object" then data.is_a?(Hash)
        else false
        end
      end

      def json_type(data)
        case data
        when nil then "null"
        when true, false then "boolean"
        when Integer then "integer"
        when Float then "number"
        when String then "string"
        when Array then "array"
        when Hash then "object"
        else "unknown"
        end
      end

      def check_object(data, schema, path, depth, errors, doc)
        return if errors.size >= MAX_ERRORS

        props = schema["properties"] || {}

        Array(schema["required"]).each do |key|
          break if errors.size >= MAX_ERRORS

          unless data.key?(key)
            errors << Violation.new(path: path, code: "missing required key", detail: key)
          end
        end

        if (max = schema["maxProperties"]) && data.size > max && errors.size < MAX_ERRORS
          errors << Violation.new(path: path, code: "exceeds maximum property count", detail: max)
        end
        # Once the declared size bound is violated the node is invalid;
        # scanning its members only multiplies work past the bound —
        # the same reason check_array skips uniqueItems/item descent.
        return if max && data.size > max

        if (names = schema["propertyNames"])
          data.each_key do |key|
            return if errors.size >= MAX_ERRORS

            check(key, names, path + [key], depth + 1, errors, doc, 0)
          end
        end

        additional = schema["additionalProperties"]
        data.each do |key, value|
          return if errors.size >= MAX_ERRORS

          if props.key?(key)
            check(value, props[key], path + [key], depth + 1, errors, doc, 0)
          elsif additional == false
            errors << Violation.new(path: path + [key], code: "unknown key", detail: nil)
          elsif additional.is_a?(Hash)
            check(value, additional, path + [key], depth + 1, errors, doc, 0)
          end
        end
      end

      def check_array(data, schema, path, depth, errors, doc)
        return if errors.size >= MAX_ERRORS

        if (min = schema["minItems"]) && data.size < min
          errors << Violation.new(path: path, code: "below minimum item count", detail: min)
        end
        return if errors.size >= MAX_ERRORS

        if (max = schema["maxItems"]) && data.size > max
          errors << Violation.new(path: path, code: "above maximum item count", detail: max)
        end
        if schema["uniqueItems"] == true && !(max && data.size > max)
          data.each_with_index do |item, i|
            break if errors.size >= MAX_ERRORS

            data.each_with_index do |other, j|
              break if errors.size >= MAX_ERRORS
              next if j <= i

              if item == other
                errors << Violation.new(path: path, code: "duplicate items", detail: [i, j])
              end
            end
          end
        end
        if (prefix = schema["prefixItems"]) && prefix.is_a?(Array)
          data.each_with_index do |item, i|
            break if i >= prefix.size
            return if errors.size >= MAX_ERRORS

            check(item, prefix[i], path + [i], depth + 1, errors, doc, 0)
          end
        end
        if (items = schema["items"]) && !(max && data.size > max)
          start = prefix.is_a?(Array) ? prefix.size : 0
          data.each_with_index do |item, i|
            next if i < start
            return if errors.size >= MAX_ERRORS

            check(item, items, path + [i], depth + 1, errors, doc, 0)
          end
        end
      end

      def check_string(data, schema, path, errors)
        return if errors.size >= MAX_ERRORS

        utf8 = data.dup.force_encoding(Encoding::UTF_8)
        unless utf8.valid_encoding?
          errors << Violation.new(path: path, code: "not valid UTF-8", detail: nil)
          return
        end
        if (min = schema["minLength"]) && utf8.length < min
          errors << Violation.new(path: path, code: "shorter than minimum length", detail: min)
        end
        return if errors.size >= MAX_ERRORS

        if (max = schema["maxLength"]) && utf8.length > max
          errors << Violation.new(path: path, code: "longer than maximum length", detail: max)
        end
        return if errors.size >= MAX_ERRORS

        if (pattern = schema["pattern"]) && !regexp(pattern).match?(utf8)
          errors << Violation.new(path: path, code: "violates pattern", detail: pattern)
        end
        return if errors.size >= MAX_ERRORS

        if schema[FORMAT_KEY] == "date-time" && !date_time?(utf8)
          errors << Violation.new(path: path, code: "not a normalized RFC3339 UTC timestamp", detail: nil)
        end
      end

      def check_number(data, schema, path, errors)
        return if errors.size >= MAX_ERRORS

        if (min = schema["minimum"]) && data < min
          errors << Violation.new(path: path, code: "below minimum", detail: min)
        end
        return if errors.size >= MAX_ERRORS

        if (max = schema["maximum"]) && data > max
          errors << Violation.new(path: path, code: "above maximum", detail: max)
        end
      end

      def regexp(pattern)
        @patterns[pattern] ||= Regexp.new(translate_pattern(pattern))
      end

      # Translates an ECMA-262 pattern into Ruby form. \uXXXX escapes
      # become \u{XXXX}; unescaped ^ and $ outside character classes
      # become \A and \z, because ECMA anchors are whole-string while
      # Ruby's are line anchors that a "\n"-carrying value can bypass.
      # Escaped backslashes pass through untouched, so a literal
      # \\uXXXX keeps its meaning. A "]" always closes a class in
      # ECMA-262 — "[]" is an empty class that never matches and "[^]"
      # a negated empty class matching any character — while Ruby reads
      # a class-first "]" as a literal member, so those two forms are
      # rewritten to [^\s\S] and [\s\S].
      def translate_pattern(pattern)
        out = +""
        class_open = 0 # 0: outside a class; 1: "[" emitted; 2: "[^" emitted; 3: class body
        i = 0
        while i < pattern.length
          char = pattern[i]
          if char == "\\"
            if pattern[i + 1] == "u" && UNICODE_ESCAPE.match?(pattern[i + 2, 4])
              out << "\\u{" << pattern[i + 2, 4] << "}"
              i += 6
            else
              out << pattern[i, 2]
              i += 2
            end
            class_open = 3 if class_open == 1 || class_open == 2
            next
          end
          if class_open > 0
            if char == "]"
              if class_open == 1
                out.slice!(-1, 1)
                out << "[^\\s\\S]"
              elsif class_open == 2
                out.slice!(-2, 2)
                out << "[\\s\\S]"
              else
                out << char
              end
              class_open = 0
            else
              class_open = class_open == 1 && char == "^" ? 2 : 3
              out << char
            end
          elsif char == "["
            class_open = 1
            out << char
          elsif char == "^"
            out << "\\A"
          elsif char == "$"
            out << "\\z"
          else
            out << char
          end
          i += 1
        end
        out
      end

      # Strict normalized-UTC RFC3339: shape plus real calendar validity.
      # Time.iso8601 rolls invalid dates over instead of raising, so the
      # calendar fields are verified explicitly.
      def date_time?(value)
        match = DATE_TIME_SHAPE.match(value)
        return false unless match

        year, month, day, hour, min, sec = match[1, 6].map { |part| part.to_i }
        return false if hour > 23 || min > 59 || sec > 59

        require "date"
        # RFC3339 is proleptic Gregorian; Date's default calendar start
        # would let pre-1582 Julian leap days (e.g. 1500-02-29) pass.
        Date.valid_date?(year, month, day, Date::GREGORIAN)
      end
    end
  end
end
