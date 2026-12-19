# frozen_string_literal: true

module Dan
  module Schema
    # Canonical JSON for semantic digests (technical-spec section 9, Taisan
    # canonical_json convention): recursively sorted object keys, compact
    # separators, UTF-8 strings, no insignificant whitespace. Arrays keep
    # their order. Digests hash "name-v1:" + canonical bytes with SHA-256.
    #
    # The emitter builds bytes deliberately: core code may not use
    # interpolation, to_s, String() or printf-style casts, so numbers are
    # rendered digit-by-digit and escapes via a nibble table.
    module CanonicalJson
      ESCAPES = {
        '"' => '\\"',
        "\\" => "\\\\",
        "\b" => "\\b",
        "\f" => "\\f",
        "\n" => "\\n",
        "\r" => "\\r",
        "\t" => "\\t"
      }.freeze

      HEX = "0123456789abcdef"

      module_function

      def emit(node)
        case node
        when Hash
          pairs = node.map do |k, v|
            unless k.is_a?(String)
              raise Error, "object key is not a string and cannot be serialized"
            end

            [k, emit_string(k) + ":" + emit(v)]
          end
          "{" + pairs.sort_by { |k, _v| k }.map { |_k, entry| entry }.join(",") + "}"
        when Array
          "[" + node.map { |v| emit(v) }.join(",") + "]"
        when String
          emit_string(node)
        when Integer
          emit_integer(node)
        when Float
          emit_float(node)
        when true
          "true"
        when false
          "false"
        when nil
          "null"
        else
          raise Error, "value cannot be serialized"
        end
      end

      # Canonical output is UTF-8 JSON: retag the string to UTF-8 and
      # reject undecodable bytes so a mislabeled input cannot produce
      # broken canonical bytes (and therefore a meaningless digest).
      def emit_string(value)
        utf8 = value.dup.force_encoding(Encoding::UTF_8)
        unless utf8.valid_encoding?
          raise Error, "string is not valid UTF-8 and cannot be serialized"
        end
        out = +'"'
        utf8.each_char do |char|
          escaped = ESCAPES[char]
          if escaped
            out << escaped
          elsif char.ord < 0x20
            out << "\\u" << HEX[char.ord >> 12] << HEX[(char.ord >> 8) & 0xf] <<
                   HEX[(char.ord >> 4) & 0xf] << HEX[char.ord & 0xf]
          else
            out << char
          end
        end
        out << '"'
      end

      def emit_integer(value)
        digits = value.abs.digits
        out = value.negative? ? (+"-") : +""
        digits.reverse_each { |d| out << (48 + d).chr }
        out
      end

      def emit_float(value)
        unless value.finite?
          raise Error, "non-finite number cannot be serialized"
        end

        require "json"
        JSON.generate(value)
      end

      def digest(prefix, node)
        require "digest"
        Digest::SHA256.hexdigest(prefix + emit(node))
      end
    end
  end
end
