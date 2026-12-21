# frozen_string_literal: true

require_relative "validator"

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

      # Bound on container nodes a single emit/digest walk expands into:
      # a shared-reference DAG would otherwise amplify a small input into
      # exponential traversal. Sized from the schema item bounds — a
      # maximum record (4096 evaluations x 64 rule outcomes plus the
      # retained snapshot) stays well under this, while pathological DAG
      # expansion is rejected early. Leaf bytes are bounded_size's
      # declared-limit business, not this bound's.
      MAX_EMIT_NODES = 1 << 24

      module_function

      # Bounded traversal: nesting past the validator's data bound
      # rejects both over-deep and cyclic documents (a cycle always
      # descends), and the node budget rejects a shared-reference DAG
      # whose expansion exceeds it — all as Error, never a stack
      # overflow.
      def emit(node, depth = 0, budget = [MAX_EMIT_NODES])
        case node
        when Hash
          if depth > Validator::MAX_DEPTH
            raise Error, "exceeds maximum nesting depth"
          end
          if (budget[0] -= 1) < 0
            raise Error, "document expands past the emit bound"
          end
          pairs = node.map do |k, v|
            unless k.is_a?(String)
              raise Error, "object key is not a string and cannot be serialized"
            end

            [k, emit_string(k) + ":" + emit(v, depth + 1, budget)]
          end
          "{" + pairs.sort_by { |k, _v| k }.map { |_k, entry| entry }.join(",") + "}"
        when Array
          if depth > Validator::MAX_DEPTH
            raise Error, "exceeds maximum nesting depth"
          end
          if (budget[0] -= 1) < 0
            raise Error, "document expands past the emit bound"
          end
          "[" + node.map { |v| emit(v, depth + 1, budget) }.join(",") + "]"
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

      # Canonical byte size of node for x-maxBytes enforcement: counts
      # emitted bytes without building the document (member order does
      # not change the total, so keys never sort). The walk aborts as
      # soon as the accumulated count exceeds limit — the partial count
      # is returned as a lower bound — so an over-bound input costs
      # O(limit) instead of a full serialization. Returns :too_deep
      # when data nesting deeper than max_depth is reached first.
      def bounded_size(node, limit, max_depth)
        measure_bounded(node, 0, limit, max_depth)
      end

      def measure_bounded(node, depth, limit, max_depth)
        return :too_deep if depth > max_depth

        case node
        when Hash
          total = 2 # {}
          node.each_with_index do |(key, value), index|
            unless key.is_a?(String)
              raise Error, "object key is not a string and cannot be serialized"
            end

            total += 1 unless index.zero? # member separator
            total += measure_string(key, limit - total)
            return total if total > limit

            total += 1 # key/value separator
            size = measure_bounded(value, depth + 1, limit, max_depth)
            return size unless size.is_a?(Integer)

            total += size
            return total if total > limit
          end
          total
        when Array
          total = 2 # []
          node.each_with_index do |value, index|
            total += 1 unless index.zero?
            return total if total > limit

            size = measure_bounded(value, depth + 1, limit, max_depth)
            return size unless size.is_a?(Integer)

            total += size
            return total if total > limit
          end
          total
        when String
          measure_string(node, limit)
        when Integer
          measure_integer(node, limit)
        when Float
          emit_float(node).bytesize
        when true then 4
        when false then 5
        when nil then 4
        else
          raise Error, "value cannot be serialized"
        end
      end

      # Emitted byte size of one integer, bounded by limit: a magnitude
      # wider than 4 * (limit + 1) bits has more than limit + 1 decimal
      # digits, so it is over-bound without materializing its digits.
      def measure_integer(value, limit)
        return 0 if limit.negative?
        return limit + 1 if value.abs.bit_length > (limit + 1) * 4

        emit_integer(value).bytesize
      end

      # Emitted byte size of one string, aborting early past limit. The
      # copy and UTF-8 validation touch only a limit-sized prefix: an
      # emitted string is at least as long as its input bytes, so a
      # longer input is over-bound without scanning or duplicating it.
      def measure_string(value, limit)
        return 0 if limit.negative?
        return limit + 1 if value.bytesize > limit

        utf8 = value.byteslice(0, value.bytesize).force_encoding(Encoding::UTF_8)
        unless utf8.valid_encoding?
          raise Error, "string is not valid UTF-8 and cannot be serialized"
        end

        total = 2 # quotes
        utf8.each_char do |char|
          escaped = ESCAPES[char]
          total += escaped ? escaped.bytesize : char.ord < 0x20 ? 6 : char.bytesize
          return total if total > limit
        end
        total
      end
    end
  end
end
