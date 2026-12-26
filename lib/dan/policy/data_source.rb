# frozen_string_literal: true

require_relative "../schema"
require_relative "yaml_parser"

module Dan
  module Policy
    # Bounded safe parsing of configuration text into plain Ruby data
    # (technical-spec section 5). YAML is decoded by the pure-Ruby
    # YamlParser below — never by object construction — so aliases, anchors
    # pulling in foreign objects, executable tags and implicit code
    # loading cannot fire. Only scalars, sequences and mappings survive;
    # duplicate mapping keys are ambiguous and rejected. Scalars resolve
    # through a strict core-schema subset — deliberately narrower than
    # YAML 1.1 implicit resolution (no octal, no sexagesimal, no .inf);
    # anything else stays a string.
    #
    # JSON decoding uses a small bounded parser (JsonParser below) so
    # duplicate object keys are rejected symmetrically with the YAML
    # path — stdlib JSON.parse cannot detect them, and the spec requires
    # duplicate ambiguous declarations to be rejected for the accepted
    # encodings.
    module DataSource
      MAX_SOURCE_BYTES = 262_144
      MAX_YAML_NODES = 8192
      MAX_YAML_DEPTH = 32

      NULL_WORDS = ["", "~", "null"].freeze
      BOOL_WORDS = { "true" => true, "false" => false }.freeze
      INT_SHAPE = /\A[-+]?(0|[1-9][0-9]*(?:_[0-9]+)*)\z/
      FLOAT_SHAPE = /\A[-+]?(0|[1-9][0-9]*(?:_[0-9]+)*)(\.[0-9]+(?:_[0-9]+)*)?([eE][-+]?[0-9]+)?\z/

      module_function

      def load_json(text, max_bytes: MAX_SOURCE_BYTES, max_nodes: JsonParser::MAX_NODES)
        unless text.is_a?(String)
          raise Schema::Error.new(
            Schema::Violation.new(path: ["$"], code: "invalid JSON", detail: "input must be a String")
          )
        end
        check_bound(text, max_bytes)
        JsonParser.new(text, max_nodes: max_nodes).parse
      end

      def load_yaml(text)
        YamlParser.new(
          text,
          max_bytes: MAX_SOURCE_BYTES,
          max_nodes: MAX_YAML_NODES,
          max_depth: MAX_YAML_DEPTH
        ).parse
      end

      def check_bound(text, max_bytes = MAX_SOURCE_BYTES)
        return if text.bytesize <= max_bytes

        raise Schema::Error.new(
          Schema::Violation.new(path: ["$"], code: "exceeds byte bound", detail: [text.bytesize, max_bytes])
        )
      end

      def resolve_tagged(value, name)
        case name
        when "str"
          value
        when "null"
          unless NULL_WORDS.include?(value)
            raise Schema::Error.new(
              Schema::Violation.new(path: ["$"], code: "invalid tagged null", detail: nil)
            )
          end
          nil
        when "bool"
          if BOOL_WORDS.key?(value)
            BOOL_WORDS[value]
          else
            raise Schema::Error.new(
              Schema::Violation.new(path: ["$"], code: "invalid tagged boolean", detail: nil)
            )
          end
        when "int"
          unless INT_SHAPE.match?(value)
            raise Schema::Error.new(
              Schema::Violation.new(path: ["$"], code: "invalid tagged integer", detail: nil)
            )
          end
          Integer(value.delete("_"), 10)
        when "float"
          unless FLOAT_SHAPE.match?(value)
            raise Schema::Error.new(
              Schema::Violation.new(path: ["$"], code: "invalid tagged float", detail: nil)
            )
          end
          finite_float(value.delete("_"))
        else
          raise Schema::Error.new(
            Schema::Violation.new(path: ["$"], code: "unsupported YAML scalar tag", detail: nil)
          )
        end
      end

      # Numeric literals that overflow Float range must not silently
      # become Infinity: the accepted grammars cannot spell a non-finite
      # value, so overflow is refused like any other invalid scalar.
      def finite_float(value)
        result = Float(value)
        return result if result.finite?

        raise Schema::Error.new(
          Schema::Violation.new(path: ["$"], code: "non-finite number", detail: nil)
        )
      end

      def implicit_scalar(value)
        return nil if NULL_WORDS.include?(value)
        return BOOL_WORDS[value] if BOOL_WORDS.key?(value)
        return Integer(value.delete("_"), 10) if INT_SHAPE.match?(value)
        return finite_float(value.delete("_")) if FLOAT_SHAPE.match?(value)

        value
      end

      # Bounded recursive-descent JSON parser for configuration text:
      # objects reject duplicate keys, nesting and node count are capped,
      # and scalars follow strict JSON grammar (no comments, trailing
      # commas, NaN or Infinity). Deliberately separate from stdlib
      # JSON.parse so the duplicate-declaration contract matches the
      # YAML path.
      class JsonParser
        MAX_DEPTH = 32
        MAX_NODES = 16_384
        NUMBER = /\A-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?\z/
        SURROGATE_HI = (0xD800..0xDBFF)
        SURROGATE_LO = (0xDC00..0xDFFF)
        HEX4 = /\A[0-9a-fA-F]{4}\z/
        ESCAPES = {
          0x22 => '"', 0x5c => "\\", 0x2f => "/", 0x62 => "\b",
          0x66 => "\f", 0x6e => "\n", 0x72 => "\r", 0x74 => "\t"
        }.freeze

        def initialize(text, max_nodes: MAX_NODES)
          @text = text.b
          @pos = 0
          @nodes = 0
          @max_nodes = max_nodes
        end

        def parse
          skip_ws
          value = parse_value(0)
          skip_ws
          invalid!("trailing content after value") if @pos < @text.bytesize
          value
        end

        private

        def invalid!(code, detail = nil)
          raise Schema::Error.new(
            Schema::Violation.new(path: ["$"], code: code, detail: detail)
          )
        end

        def skip_ws
          while @pos < @text.bytesize
            b = @text.getbyte(@pos)
            break unless b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d

            @pos += 1
          end
        end

        def parse_value(depth)
          invalid!("exceeds maximum nesting depth", MAX_DEPTH) if depth > MAX_DEPTH
          @nodes += 1
          invalid!("exceeds JSON node bound", @max_nodes) if @nodes > @max_nodes
          skip_ws
          b = @text.getbyte(@pos) or invalid!("unexpected end of input")
          case b
          when 0x7b then parse_object(depth)
          when 0x5b then parse_array(depth)
          when 0x22 then parse_string
          when 0x74 then parse_literal("true", true)
          when 0x66 then parse_literal("false", false)
          when 0x6e then parse_literal("null", nil)
          else parse_number
          end
        end

        def parse_literal(word, value)
          if @text[@pos, word.bytesize] == word
            @pos += word.bytesize
            value
          else
            invalid!("invalid literal")
          end
        end

        def parse_object(depth)
          @pos += 1
          out = {}
          skip_ws
          if @text.getbyte(@pos) == 0x7d
            @pos += 1
            return out
          end

          loop do
            skip_ws
            unless @text.getbyte(@pos) == 0x22
              invalid!("object key must be a string")
            end
            key = parse_string
            invalid!("duplicate mapping key", key) if out.key?(key)
            skip_ws
            unless @text.getbyte(@pos) == 0x3a
              invalid!("expected ':' in object")
            end
            @pos += 1
            out[key] = parse_value(depth + 1)
            skip_ws
            b = @text.getbyte(@pos) or invalid!("unterminated object")
            @pos += 1
            break if b == 0x7d

            invalid!("expected ',' or '}' in object") unless b == 0x2c
          end
          out
        end

        def parse_array(depth)
          @pos += 1
          items = []
          skip_ws
          if @text.getbyte(@pos) == 0x5d
            @pos += 1
            return items
          end

          loop do
            items << parse_value(depth + 1)
            skip_ws
            b = @text.getbyte(@pos) or invalid!("unterminated array")
            @pos += 1
            break if b == 0x5d

            invalid!("expected ',' or ']' in array") unless b == 0x2c
          end
          items
        end

        def parse_string
          @pos += 1
          out = "".b
          loop do
            b = @text.getbyte(@pos) or invalid!("unterminated string")
            if b == 0x22
              @pos += 1
              break
            elsif b == 0x5c
              out << parse_escape.b
            elsif b < 0x20
              invalid!("unescaped control character in string")
            else
              out << b.chr
              @pos += 1
            end
          end
          out.force_encoding(Encoding::UTF_8)
          invalid!("invalid UTF-8 in string") unless out.valid_encoding?
          out
        end

        def parse_escape
          @pos += 1
          b = @text.getbyte(@pos) or invalid!("unterminated escape")
          @pos += 1
          if b == 0x75
            code = read_hex4
            if SURROGATE_HI.cover?(code)
              pair = read_low_surrogate
              return (0x10000 + ((code - 0xD800) << 10) + (pair - 0xDC00)).chr(Encoding::UTF_8)
            end
            invalid!("lone low surrogate escape") if SURROGATE_LO.cover?(code)

            code.chr(Encoding::UTF_8)
          elsif (esc = ESCAPES[b])
            esc
          else
            invalid!("unrecognized escape")
          end
        end

        def read_hex4
          slice = @text[@pos, 4]
          unless slice && HEX4.match?(slice)
            invalid!("invalid unicode escape")
          end
          @pos += 4
          slice.to_i(16)
        end

        def read_low_surrogate
          unless @text[@pos, 2] == "\\u"
            invalid!("unpaired high surrogate escape")
          end
          @pos += 2
          code = read_hex4
          unless SURROGATE_LO.cover?(code)
            invalid!("unpaired high surrogate escape")
          end
          code
        end

        def parse_number
          start = @pos
          while @pos < @text.bytesize
            b = @text.getbyte(@pos)
            break unless (b >= 0x30 && b <= 0x39) || b == 0x2d || b == 0x2b ||
                         b == 0x2e || b == 0x65 || b == 0x45

            @pos += 1
          end
          slice = @text[start...@pos]
          invalid!("invalid number or literal") unless slice && NUMBER.match?(slice)
          if slice.include?(".") || slice.include?("e") || slice.include?("E")
            DataSource.finite_float(slice)
          else
            Integer(slice, 10)
          end
        end
      end
    end
  end
end
