# frozen_string_literal: true

module Dan
  module Policy
    # Bounded safe-data YAML decoder for dan.config/v1 (technical-spec
    # section 5, D-04). This is a strict, deliberately small YAML subset
    # implemented in pure Ruby so the same parser compiles and runs under
    # CRuby and the pinned Spinel compiler — it intentionally does not use
    # Psych's parser/node APIs, which are absent from Spinel's bundled
    # psych. It supports the configuration grammar Dan documents: block
    # mappings/sequences, single-line flow mappings/sequences, plain,
    # single-quoted and double-quoted scalars, comments, document markers
    # and standard !! scalar/container tags. Aliases, other executable or
    # non-standard tags, duplicate mapping keys, multi-document streams
    # and invalid/unsupported syntax fail closed as Schema::Error.
    class YamlParser
      TAG_PREFIX = "tag:yaml.org,2002:"
      CONTAINER_TAGS = %w[seq map].freeze
      SCALAR_TAGS = %w[str null bool int float].freeze
      # Block scalar header: indicator, then chomping and/or explicit
      # indentation in either order ("|2+" and "|+2" are both valid).
      BLOCK_SCALAR_HEADER = /\A([|>])(?:([+-])([1-9])?|([1-9])([+-])?)?\z/
      YAML_ESCAPES = {
        "0" => "\u0000", "a" => "\u0007", "b" => "\b", "t" => "\t",
        "n" => "\n", "v" => "\v", "f" => "\f", "r" => "\r",
        "e" => "\u001b", " " => " ", "\"" => "\"", "/" => "/",
        "\\" => "\\", "N" => "\u0085", "_" => "\u00a0",
        "L" => "\u2028", "P" => "\u2029"
      }.freeze

      def initialize(text, max_bytes:, max_nodes:, max_depth:)
        @max_nodes = max_nodes
        @max_depth = max_depth
        @nodes = 0
        @pos = 0
        @current_raw = 0
        if text.nil? || !text.is_a?(String)
          invalid_yaml!("input must be a String")
        end
        @text = text.encoding == Encoding::UTF_8 ? text : text.dup.force_encoding(Encoding::UTF_8)
        invalid_yaml!("input is not valid UTF-8") unless @text.valid_encoding?
        if @text.bytesize > max_bytes
          raise_error("exceeds byte bound", [@text.bytesize, max_bytes])
        end
        # Reject NUL/control bytes that YAML cannot represent as config data.
        if @text.match?(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f-\u009f]/)
          invalid_yaml!("input contains a disallowed control character")
        end
        @raw_lines = @text.gsub("\r\n", "\n").gsub("\r", "\n").split("\n", -1)
        @lines = build_content_lines
      end

      def parse
        return nil if @lines.empty?

        value = parse_block(@lines[0][1], 0, -1)
        if @pos < @lines.length
          invalid_yaml!("unexpected trailing content")
        end
        value
      rescue Schema::Error
        raise
      rescue StandardError => e
        invalid_yaml!(e.message)
      end

      # Used by DataSource for mapping-key validation diagnostics.
      def self.parse_error(code, detail = nil)
        Schema::Error.new(
          Schema::Violation.new(path: ["$"], code: code, detail: detail)
        )
      end

      # Internal hooks used by FlowParser (public so the nested parser can
      # call them without dynamic dispatch).
      def flow_error!(code, detail = nil)
        error!(code, detail)
      end

      def flow_invalid_yaml!(message)
        invalid_yaml!(message)
      end

      def flow_bump_node!(depth)
        bump_node!(depth)
      end

      def flow_normalize_tag(token)
        normalize_tag(token)
      end

      def flow_validate_plain_scalar!(scalar)
        validate_plain_scalar!(scalar)
      end

      private

      def error!(code, detail = nil)
        raise self.class.parse_error(code, detail)
      end

      def invalid_yaml!(message)
        error!("invalid YAML", message)
      end

      def raise_error(code, detail)
        error!(code, detail)
      end

      # Builds a filtered view of raw lines: [raw_index, indent, text].
      # Blank and comment-only lines are dropped; document markers are
      # validated for the exactly-one-document contract.
      def build_content_lines
        out = []
        seen_start = false
        seen_end = false
        content_seen = false
        raw = 0
        while raw < @raw_lines.length
          line = @raw_lines[raw]
          line = line.sub(/\A\uFEFF/, "") if raw == 0
          if line.strip.empty?
            raw += 1
            next
          end
          tab_in_indent = line[/\A[ \t]*/].include?("\t")
          indent = 0
          while indent < line.bytesize && line.getbyte(indent) == 0x20
            indent += 1
          end
          rest = line.byteslice(indent..-1) || ""
          # Document markers only at column zero. Marker text must be
          # followed by whitespace/EOL (with an optional comment), never
          # silently discard trailing content or malformed marker forms.
          if indent == 0 && rest.start_with?("---", "...")
            marker = rest.start_with?("---") ? "---" : "..."
            unless rest == marker || rest.start_with?(marker + " ", marker + "\t")
              invalid_yaml!("invalid document marker")
            end
            tail = (rest[3..] || "").strip
            unless tail.empty? || tail.start_with?("#")
              invalid_yaml!("unexpected content after document marker")
            end
            if marker == "---"
              if seen_start || seen_end || content_seen
                raise_error("expected exactly one YAML document", 2)
              end
              seen_start = true
            else
              if seen_end
                raise_error("expected exactly one YAML document", 2)
              end
              seen_end = true
            end
            raw += 1
            next
          end
          if rest.empty? || rest.lstrip.start_with?("#")
            raw += 1
            next
          end
          if seen_end
            raise_error("expected exactly one YAML document", 2)
          end
          out << [raw, indent, rest.rstrip, tab_in_indent]
          content_seen = true
          raw += 1
        end
        out
      end

      def bump_node!(depth)
        if depth > @max_depth
          raise_error("exceeds maximum nesting depth", @max_depth)
        end
        @nodes += 1
        if @nodes > @max_nodes
          raise_error("exceeds YAML node bound", @max_nodes)
        end
      end

      # Tabs are invalid in block-structure indentation but valid inside
      # flow collection continuation lines, which gather_flow consumes
      # without going through the block parsers.
      def check_tab_indent!(line)
        invalid_yaml!("tab in indentation") if line[3]
      end

      def parse_block(indent, depth, continuation_parent = indent)
        line = @lines[@pos]
        unless line && line[1] == indent
          invalid_yaml!("expected block content")
        end
        check_tab_indent!(line)
        text = line[2]
        if seq_item?(text)
          bump_node!(depth)
          parse_sequence(indent, depth)
        elsif !find_mapping_colon(text).nil?
          bump_node!(depth)
          parse_mapping(indent, depth, nil)
        else
          @current_raw = line[0]
          @pos += 1
          parse_inline_block(text, depth, continuation_parent)
        end
      end

      def seq_item?(text)
        text == "-" || text.start_with?("- ", "-\t")
      end

      def parse_sequence(indent, depth)
        items = []
        while @pos < @lines.length
          line = @lines[@pos]
          break if line[1] < indent
          break if line[1] != indent
          break unless seq_item?(line[2])
          check_tab_indent!(line)

          text = line[2]
          raw_index = line[0]
          @current_raw = raw_index
          if text == "-" || (text[1..] || "").strip.empty?
            @pos += 1
            nxt = @lines[@pos]
            if nxt && nxt[1] > indent
              items << parse_block(nxt[1], depth + 1, indent)
            else
              items << nil
              bump_node!(depth + 1)
            end
            next
          end

          after_dash = text[1..] || ""
          spaces = 0
          while spaces < after_dash.bytesize && after_dash.getbyte(spaces) == 0x20
            spaces += 1
          end
          if spaces < after_dash.bytesize && after_dash.getbyte(spaces) == 0x09
            invalid_yaml!("tab after sequence indicator")
          end
          rest = after_dash.byteslice(spaces..-1) || ""
          content_indent = indent + 1 + spaces
          @pos += 1

          if seq_item?(rest)
            items << parse_compact_sequence(rest, depth + 1, content_indent, raw_index)
          elsif mapping_entry_text?(rest)
            bump_node!(depth + 1)
            items << parse_mapping(content_indent, depth + 1, [rest, content_indent, raw_index])
          else
            stripped_rest = strip_inline_comment(rest).strip
            tag_name, remainder, had_props = parse_properties(stripped_rest)
            if had_props && remainder.empty?
              nxt = @lines[@pos]
              if nxt && nxt[1] > indent
                items << apply_tag(tag_name, parse_block(nxt[1], depth + 1, indent))
              else
                bump_node!(depth + 1)
                items << apply_tag(tag_name, nil)
              end
            elsif block_scalar_header(remainder)
              value = parse_block_scalar(remainder, indent, depth + 1, raw_index)
              advance_past_block(raw_index)
              items << apply_tag(tag_name, value)
            else
              items << parse_inline_block(rest, depth + 1, indent)
            end
          end
        end
        if @pos < @lines.length && @lines[@pos][1] > indent
          invalid_yaml!("unexpected indentation in sequence")
        end
        items
      end

      def parse_compact_sequence(text, depth, content_indent, raw_index)
        bump_node!(depth)
        after = text[1..] || ""
        spaces = 0
        while spaces < after.bytesize && after.getbyte(spaces) == 0x20
          spaces += 1
        end
        rest = after.byteslice(spaces..-1) || ""
        stripped = strip_inline_comment(rest).strip
        child_indent = content_indent + 1 + spaces
        if stripped.empty?
          bump_node!(depth + 1)
          return [nil]
        end
        if seq_item?(rest)
          return [parse_compact_sequence(rest, depth + 1, child_indent, raw_index)]
        end
        if mapping_entry_text?(rest)
          bump_node!(depth + 1)
          return [parse_mapping(child_indent, depth + 1, [rest, child_indent, raw_index])]
        end
        if block_scalar_header(stripped)
          value = parse_block_scalar(stripped, content_indent, depth + 1, raw_index)
          advance_past_block(raw_index)
          return [value]
        end
        [parse_inline_block(rest, depth + 1, child_indent - 1, raw_index)]
      end

      def mapping_entry_text?(text)
        colon = find_mapping_colon(text)
        return false if colon.nil?
        return false if text.start_with?("{") || text.start_with?("[")

        true
      end

      def parse_mapping(indent, depth, first_entry)
        entries = {}
        first = first_entry
        while true
          if first
            text = first[0]
            raw_index = first[2]
            first = nil
          else
            break if @pos >= @lines.length
            line = @lines[@pos]
            break if line[1] < indent
            invalid_yaml!("unexpected indentation in mapping") if line[1] > indent
            check_tab_indent!(line)
            text = line[2]
            unless mapping_entry_text?(text)
              if seq_item?(text)
                invalid_yaml!("sequence item in mapping")
              end
              invalid_yaml!("expected mapping entry")
            end
            raw_index = line[0]
            @pos += 1
          end

          @current_raw = raw_index
          colon = find_mapping_colon(text)
          invalid_yaml!("expected mapping colon") if colon.nil?
          key_text = text[0...colon].strip
          invalid_yaml!("empty mapping key") if key_text.empty?
          key = parse_key(key_text, depth + 1)
          raise_error("YAML merge key is not permitted", nil) if key == "<<"
          if entries.key?(key)
            raise_error("duplicate mapping key", key)
          end

          rest_text = text[(colon + 1)..] || ""
          rest = strip_inline_comment(rest_text).strip
          value =
            if rest.empty?
              nxt = @lines[@pos]
              if nxt && nxt[1] > indent
                parse_block(nxt[1], depth + 1, indent)
              elsif nxt && nxt[1] == indent && seq_item?(nxt[2])
                bump_node!(depth + 1)
                parse_sequence(indent, depth + 1)
              else
                bump_node!(depth + 1)
                nil
              end
            else
              tag_name, remainder, had_props = parse_properties(rest)
              if had_props && remainder.empty?
                nxt = @lines[@pos]
                if nxt && nxt[1] > indent
                  apply_tag(tag_name, parse_block(nxt[1], depth + 1, indent))
                elsif nxt && nxt[1] == indent && seq_item?(nxt[2])
                  bump_node!(depth + 1)
                  apply_tag(tag_name, parse_sequence(indent, depth + 1))
                else
                  bump_node!(depth + 1)
                  apply_tag(tag_name, nil)
                end
              elsif block_scalar_header(remainder)
                value = parse_block_scalar(remainder, indent, depth + 1, raw_index)
                advance_past_block(raw_index)
                apply_tag(tag_name, value)
              else
                parse_inline_block(rest, depth + 1, indent, raw_index)
              end
            end
          entries[key] = value
        end
        entries
      end

      def parse_properties(text)
        chars = text.chars
        pos = 0
        tag_name = nil
        anchor_seen = false
        while pos < chars.length
          case chars[pos]
          when "&"
            m = /\G&([^\s\[\]{},]+)\s*/.match(text, pos)
            invalid_yaml!("invalid anchor") unless m
            invalid_yaml!("multiple YAML anchors") if anchor_seen
            anchor_seen = true
            pos = m.end(0)
          when "*"
            m = /\G\*([^\s\[\]{},]+)/.match(text, pos)
            raise_error("YAML alias is not permitted", m ? m[1] : nil)
          when "!"
            m = /\G(![^\s\[\]{},]+)\s*/.match(text, pos)
            invalid_yaml!("invalid tag") unless m
            invalid_yaml!("multiple YAML tags") unless tag_name.nil?
            tag_name = normalize_tag(m[1])
            pos = m.end(0)
          else
            break
          end
        end
        remainder = pos.zero? ? text : (text[pos..] || "")
        [tag_name, remainder, !pos.zero?]
      end

      def apply_tag(tag_name, value)
        return value if tag_name.nil?

        return value if CONTAINER_TAGS.include?(tag_name)
        unless SCALAR_TAGS.include?(tag_name)
          raise_error("unsupported YAML scalar tag", nil)
        end
        if value.is_a?(Hash) || value.is_a?(Array)
          invalid_yaml!("scalar tag requires a scalar value")
        end
        if tag_name == "str"
          return value if value.is_a?(String)
          return "true" if value == true
          return "false" if value == false
          return "" if value.nil?
          if value.is_a?(Integer)
            digits = value.abs.digits.reverse.join
            return value.negative? ? "-" + digits : digits
          end
          invalid_yaml!("invalid tagged string")
        end
        return value unless value.is_a?(String)
        DataSource.resolve_tagged(value, tag_name)
      end

      def parse_key(text, depth)
        bump_node!(depth)
        value = parse_inline_fragment(text, depth)
        unless value.is_a?(String)
          raise_error("YAML mapping key must be a plain string", nil)
        end
        value
      end

      # Parses an inline value appearing after "key:" or "-" on the same
      # content line. May consume additional lines when a flow collection
      # spans lines. @pos already points past the owning line.
      def parse_inline_block(rest, depth, parent_indent, raw_index = @current_raw)
        stripped = strip_inline_comment(rest).strip
        if stripped.empty?
          bump_node!(depth)
          return nil
        end
        if stripped.start_with?("[") || stripped.start_with?("{")
          gathered = gather_flow(stripped)
          return parse_flow_document(gathered, depth)
        end
        # Tag/anchor properties can precede a flow collection.
        property_text = strip_properties(stripped)
        if property_text.start_with?("[") || property_text.start_with?("{")
          gathered = gather_flow(stripped)
          return parse_flow_document(gathered, depth)
        end
        bump_node!(depth)
        # A plain scalar may continue on indented following lines; join
        # them with a folded space to match YAML's plain multiline rule.
        if plain_scalar_continuation?(stripped)
          value_text = +stripped
          prev_raw = raw_index
          while @pos < @lines.length
            nxt = @lines[@pos]
            check_tab_indent!(nxt)
            break unless nxt[1] > parent_indent
            break if mapping_entry_text?(nxt[2]) || seq_item?(nxt[2]) || nxt[2].start_with?("#")
            blank_lines = 0
            comment_between = false
            raw = prev_raw + 1
            while raw < nxt[0]
              between = @raw_lines[raw]
              if between.strip.empty?
                blank_lines += 1
              elsif between.lstrip.start_with?("#")
                comment_between = true
              end
              raw += 1
            end
            break if comment_between
            value_text << (blank_lines.positive? ? "\n" * blank_lines : " ")
            value_text << strip_inline_comment(nxt[2]).strip
            prev_raw = nxt[0]
            @pos += 1
          end
          return parse_inline_fragment(value_text, depth)
        end
        parse_inline_fragment(stripped, depth)
      end

      def plain_scalar_continuation?(text)
        return false if text.empty?
        return false if text.start_with?("'", "\"", "[", "{", "!", "&", "*", "|", ">")

        true
      end

      def strip_properties(text)
        s = text
        chars = s.chars
        pos = 0
        while pos < chars.length
          if chars[pos] == "&"
            m = /\G&[^\s\[\]{},]+/.match(s, pos)
            break unless m
            pos = m.end(0)
            pos += 1 while pos < chars.length && chars[pos].ord <= 0x20
          else
            break
          end
        end
        pos.zero? ? s : (s[pos..] || "")
      end

      def gather_flow(first)
        text = first.dup
        chars = text.chars
        quote = nil
        escape = false
        depth = 0
        i = 0
        token_start = true
        loop do
          while i < chars.length
            ch = chars[i]
            if quote
              if quote == "\""
                if escape
                  escape = false
                elsif ch == "\\"
                  escape = true
                elsif ch == "\""
                  quote = nil
                end
              elsif ch == "'"
                if chars[i + 1] == "'"
                  i += 1
                else
                  quote = nil
                end
              end
            else
              case ch
              when "\"", "'"
                if token_start
                  quote = ch
                  token_start = false
                end
              when "&"
                if token_start
                  m = /\G&[^\s\[\]{},]+/.match(text, i)
                  if m
                    i = m.end(0)
                    next
                  end
                end
                token_start = false
              when "!"
                if token_start
                  m = /\G![^\s\[\]{},]+/.match(text, i)
                  if m
                    i = m.end(0)
                    next
                  end
                end
                token_start = false
              when "[", "{"
                depth += 1
                token_start = true
              when "]", "}"
                depth -= 1
                invalid_yaml!("unexpected flow delimiter") if depth < 0
                token_start = false
              when ","
                token_start = true
              when ":"
                nxt = chars[i + 1]
                token_start = nxt.nil? || nxt.match?(/\s/) ||
                              ["[", "{", ",", "]", "}", "\"", "'"].include?(nxt)
              when "#"
                if i == 0 || chars[i - 1].match?(/\s/)
                  break
                end
                token_start = false
              when " ", "\t", "\n"
                # whitespace keeps token_start unchanged
              else
                token_start = false
              end
            end
            i += 1
          end
          break if quote.nil? && depth.zero?
          if @pos >= @lines.length
            invalid_yaml!("unterminated flow collection")
          end
          nxt = @lines[@pos]
          @pos += 1
          addition = " " + strip_inline_comment(nxt[2]).strip
          text << addition
          chars.concat(addition.chars)
        end
        text
      end

      def parse_flow_document(text, depth)
        flow = FlowParser.new(text, self, depth)
        value = flow.parse
        flow.ensure_end!
        value
      end

      def parse_inline_fragment(text, depth)
        s = text.strip
        return nil if s.empty?

        tag_name, s, = parse_properties(s)

        if s.start_with?("[") || s.start_with?("{")
          if tag_name && !CONTAINER_TAGS.include?(tag_name)
            raise_error("unsafe YAML tag", nil)
          end
          return parse_flow_document(s, depth)
        end

        was_quoted = s.start_with?("\"", "'")
        scalar =
          if s.start_with?("\"")
            parse_double_quoted(s)
          elsif s.start_with?("'")
            parse_single_quoted(s)
          else
            # Plain scalar: comments were stripped before this method.
            s
          end

        validate_plain_scalar!(scalar) unless was_quoted
        if tag_name.nil?
          return scalar if was_quoted
          return DataSource.implicit_scalar(scalar)
        end
        unless SCALAR_TAGS.include?(tag_name)
          raise_error("unsupported YAML scalar tag", nil)
        end
        DataSource.resolve_tagged(scalar, tag_name)
      end

      # Block-context plain scalars cannot begin with an indicator followed
      # by whitespace/EOL (sequence/key/mapping) or contain a mapping-value
      # indicator (`:` followed by whitespace or EOL). URLs and other
      # non-indicator colons remain valid plain text.
      def validate_plain_scalar!(scalar)
        if scalar.match?(/\A[|>%,\]}]/) || scalar.match?(/\A[@\x60]/) || scalar.match?(/\A[-?:](?:[ \t]|\z)/)
          invalid_yaml!("invalid plain scalar indicator")
        end
        if scalar.match?(/:(?:[ \t]|\z)/)
          invalid_yaml!("mapping indicator in plain scalar")
        end
      end

      def normalize_tag(token)
        if token.start_with?("!!")
          name = token[2..] || ""
          invalid_yaml!("empty YAML tag") if name.empty?
          return name
        end
        if token.start_with?("!<") && token.end_with?(">")
          inner = token[2...-1]
          if inner.start_with?(TAG_PREFIX)
            return inner[TAG_PREFIX.length..] || ""
          end
        end
        raise_error("unsafe YAML tag", nil)
      end

      def parse_double_quoted(text)
        invalid_yaml!("unterminated double-quoted scalar") unless text.start_with?("\"")
        out = +""
        chars = text.chars
        i = 1
        closed = false
        while i < chars.length
          ch = chars[i]
          if ch == "\""
            i += 1
            closed = true
            break
          elsif ch == "\\"
            i += 1
            invalid_yaml!("unterminated escape") if i >= chars.length
            esc = chars[i]
            if YAML_ESCAPES.key?(esc)
              out << YAML_ESCAPES[esc]
              i += 1
            elsif esc == "x"
              out << read_hex_escape(text, i + 1, 2)
              i += 3
            elsif esc == "u"
              out << read_hex_escape(text, i + 1, 4)
              i += 5
            elsif esc == "U"
              out << read_hex_escape(text, i + 1, 8)
              i += 9
            elsif esc == "\n"
              i += 1
            else
              invalid_yaml!("unrecognized escape")
            end
          else
            out << ch
            i += 1
          end
        end
        invalid_yaml!("unterminated double-quoted scalar") unless closed
        tail = text[i..]
        tail = "" if tail.nil?
        tail = tail.strip
        unless tail.empty? || tail.start_with?("#")
          invalid_yaml!("trailing content after quoted scalar")
        end
        out
      end

      def read_hex_escape(text, start, count)
        slice = text[start, count]
        unless slice && slice.length == count && slice.match?(/\A[0-9a-fA-F]+\z/)
          invalid_yaml!("invalid escape sequence")
        end
        code = slice.to_i(16)
        if code > 0x10FFFF || (0xD800..0xDFFF).cover?(code)
          invalid_yaml!("invalid Unicode code point")
        end
        code.chr(Encoding::UTF_8)
      end

      def parse_single_quoted(text)
        invalid_yaml!("unterminated single-quoted scalar") unless text.start_with?("'")
        out = +""
        chars = text.chars
        i = 1
        closed = false
        while i < chars.length
          ch = chars[i]
          if ch == "'"
            if chars[i + 1] == "'"
              out << "'"
              i += 2
            else
              i += 1
              closed = true
              break
            end
          else
            out << ch
            i += 1
          end
        end
        invalid_yaml!("unterminated single-quoted scalar") unless closed
        tail = text[i..]
        tail = "" if tail.nil?
        tail = tail.strip
        unless tail.empty? || tail.start_with?("#")
          invalid_yaml!("trailing content after quoted scalar")
        end
        out
      end

      def find_mapping_colon(text)
        chars = text.chars
        quote = nil
        escape = false
        depth = 0
        i = 0
        token_start = true
        while i < chars.length
          ch = chars[i]
          if quote
            if quote == "\""
              if escape
                escape = false
              elsif ch == "\\"
                escape = true
              elsif ch == "\""
                quote = nil
              end
            elsif ch == "'"
              if chars[i + 1] == "'"
                i += 1
              else
                quote = nil
              end
            end
          else
            case ch
            when "\"", "'"
              if token_start
                quote = ch
                token_start = false
              end
            when "&", "!"
              if token_start
                pattern = ch == "&" ? /\G&[^\s\[\]{},]+/ : /\G![^\s\[\]{},]+/
                m = pattern.match(text, i)
                if m
                  i = m.end(0)
                  next
                end
              end
              token_start = false
            when "[", "{"
              depth += 1
              token_start = true
            when "]", "}"
              depth -= 1
              token_start = false
            when ","
              token_start = true
            when "#"
              if i == 0 || chars[i - 1].match?(/\s/)
                break
              end
              token_start = false
            when ":"
              if depth == 0
                nxt = chars[i + 1]
                return i if nxt.nil? || nxt == " " || nxt == "\t"
              end
              nxt = chars[i + 1]
              token_start = nxt.nil? || nxt.match?(/\s/) ||
                            ["[", "{", ",", "]", "}"].include?(nxt) ||
                            (depth.positive? && ["\"", "'"].include?(nxt))
            when " ", "\t"
              # whitespace keeps token_start unchanged
            when "-", "?"
              token_start = token_start && (chars[i + 1].nil? || chars[i + 1].match?(/\s/))
            else
              token_start = false
            end
          end
          i += 1
        end
        nil
      end

      def strip_inline_comment(text)
        chars = text.chars
        quote = nil
        escape = false
        depth = 0
        i = 0
        token_start = true
        while i < chars.length
          ch = chars[i]
          if quote
            if quote == "\""
              if escape
                escape = false
              elsif ch == "\\"
                escape = true
              elsif ch == "\""
                quote = nil
              end
            elsif ch == "'"
              if chars[i + 1] == "'"
                i += 1
              else
                quote = nil
              end
            end
          else
            case ch
            when "\"", "'"
              if token_start
                quote = ch
                token_start = false
              end
            when "&", "!"
              if token_start
                pattern = ch == "&" ? /\G&[^\s\[\]{},]+/ : /\G![^\s\[\]{},]+/
                m = pattern.match(text, i)
                if m
                  i = m.end(0)
                  next
                end
              end
              token_start = false
            when "[", "{"
              depth += 1
              token_start = true
            when "]"
              depth -= 1 if depth.positive?
              token_start = false
            when "}"
              depth -= 1 if depth.positive?
              token_start = false
            when ","
              token_start = true
            when "#"
              return text[0...i] if i == 0 || chars[i - 1].match?(/\s/)
              token_start = false
            when ":"
              nxt = chars[i + 1]
              token_start = nxt.nil? || nxt.match?(/\s/) ||
                            ["[", "{", ",", "]", "}"].include?(nxt) ||
                            (depth.positive? && ["\"", "'"].include?(nxt))
            when " ", "\t"
              # whitespace keeps token_start unchanged
            when "-", "?"
              token_start = token_start && (chars[i + 1].nil? || chars[i + 1].match?(/\s/))
            else
              token_start = false
            end
          end
          i += 1
        end
        text
      end

      def block_scalar_header(text)
        m = BLOCK_SCALAR_HEADER.match(text.strip)
        return nil unless m

        [m[1], m[2] || m[5] || "", (m[3] || m[4] || 0).to_i]
      end

      def parse_block_scalar(header_text, parent_indent, depth, raw_index)
        header = block_scalar_header(header_text)
        invalid_yaml!("invalid block scalar header") unless header
        bump_node!(depth)
        style, chomp, explicit_indent = header
        raw = raw_index + 1
        collected = []
        content_indent = explicit_indent > 0 ? parent_indent + explicit_indent : nil
        while raw < @raw_lines.length
          line = @raw_lines[raw]
          if line.strip.empty?
            break if raw == @raw_lines.length - 1
            collected << ""
            raw += 1
            next
          end
          indent = 0
          while indent < line.bytesize && line.getbyte(indent) == 0x20
            indent += 1
          end
          if line.getbyte(indent) == 0x09 &&
             (content_indent.nil? ? indent <= parent_indent : indent < content_indent)
            invalid_yaml!("tab in indentation")
          end
          break if indent <= parent_indent
          if content_indent.nil?
            content_indent = indent
          end
          break if indent < content_indent
          collected << (line.byteslice(content_indent..-1) || "")
          raw += 1
        end
        trailing_blanks = 0
        idx = collected.length - 1
        while idx >= 0 && collected[idx].empty?
          trailing_blanks += 1
          idx -= 1
        end
        core = idx >= 0 ? collected[0..idx] : []
        body =
          if core.empty?
            +""
          elsif style == "|"
            core.join("\n")
          else
            fold_block_lines(core)
          end
        if core.empty?
          body = chomp == "+" ? "\n" * trailing_blanks : +""
        else
          case chomp
          when "-"
            # strip: no trailing line break
          when "+"
            body = body + "\n" + ("\n" * trailing_blanks)
          else
            body = body + "\n"
          end
        end
        @block_stop_raw = raw
        body
      end

      # YAML folded-scalar rules: a line break between two normal text
      # lines folds to a space; breaks adjacent to blank or more-indented
      # lines stay as newlines; leading blank lines are preserved.
      def fold_block_lines(lines)
        out = +""
        prev_kind = nil
        pending_blank = 0
        lines.each do |line|
          if line.empty?
            pending_blank += 1
            next
          end
          kind = line.start_with?(" ", "\t") ? :more : :text
          if prev_kind.nil?
            out << ("\n" * pending_blank)
          elsif pending_blank > 0
            out << ("\n" * pending_blank)
            out << "\n" if prev_kind == :more || kind == :more
          elsif prev_kind == :text && kind == :text
            out << " "
          else
            out << "\n"
          end
          pending_blank = 0
          out << line
          prev_kind = kind
        end
        out
      end

      def advance_past_block(raw_index)
        @current_raw = raw_index
        limit = @block_stop_raw || (raw_index + 1)
        while @pos < @lines.length && @lines[@pos][0] < limit
          @pos += 1
        end
      end
    end

    # Character-level parser for a single flow collection ([...] / {...})
    # possibly joined from multiple source lines.
    class YamlParser
      class FlowParser
        def initialize(text, owner, depth)
          @text = text
          @chars = text.chars
          @owner = owner
          @depth = depth
          @i = 0
          @len = @chars.length
        end

        def parse
          skip_ws
          value = parse_node(@depth)
          skip_ws
          value
        end

        def ensure_end!
          skip_ws
          invalid_yaml!("trailing content after flow collection") if @i < @len
        end

        private

        def invalid_yaml!(message)
          @owner.flow_invalid_yaml!(message)
        end

        def error!(code, detail = nil)
          @owner.flow_error!(code, detail)
        end

        def bump_node!(depth)
          @owner.flow_bump_node!(depth)
        end

        def skip_ws
          while @i < @len
            ch = @chars[@i]
            break unless ch == " " || ch == "\t" || ch == "\n"

            @i += 1
          end
        end

        def parse_node(depth)
          bump_node!(depth)
          skip_ws
          invalid_yaml!("unexpected end of flow collection") if @i >= @len
          tag_name = nil
          anchor_seen = false
          loop do
            ch = @chars[@i]
            if ch == "&"
              m = /\G&([^\s\[\]{},]+)\s*/.match(@text, @i)
              invalid_yaml!("invalid anchor") unless m
              invalid_yaml!("multiple YAML anchors") if anchor_seen
              anchor_seen = true
              @i = m.end(0)
              next
            elsif ch == "*"
              m = /\G\*([^\s\[\]{},]+)/.match(@text, @i)
              raise_error("YAML alias is not permitted", m ? m[1] : nil)
            elsif ch == "!"
              m = /\G(![^\s\[\]{},]+)\s*/.match(@text, @i)
              invalid_yaml!("invalid tag") unless m
              invalid_yaml!("multiple YAML tags") unless tag_name.nil?
              tag_name = @owner.flow_normalize_tag(m[1])
              @i = m.end(0)
              next
            end
            break
          end

          ch = @chars[@i]
          if ch == "["
            if tag_name && !CONTAINER_TAGS.include?(tag_name)
              error!("unsafe YAML tag", nil)
            end
            return parse_sequence(depth)
          elsif ch == "{"
            if tag_name && !CONTAINER_TAGS.include?(tag_name)
              error!("unsafe YAML tag", nil)
            end
            return parse_mapping(depth)
          end

          raw, quoted = parse_scalar_token
          if tag_name.nil?
            return raw if quoted

            return DataSource.implicit_scalar(raw)
          end
          unless SCALAR_TAGS.include?(tag_name)
            error!("unsupported YAML scalar tag", nil)
          end
          DataSource.resolve_tagged(raw, tag_name)
        end

        def parse_sequence(depth)
          @i += 1
          items = []
          skip_ws
          if @i < @len && @chars[@i] == "]"
            @i += 1
            return items
          end
          loop do
            skip_ws
            invalid_yaml!("unterminated flow sequence") if @i >= @len
            items << parse_node(depth + 1)
            skip_ws
            invalid_yaml!("unterminated flow sequence") if @i >= @len
            ch = @chars[@i]
            if ch == ","
              @i += 1
              skip_ws
              if @i < @len && @chars[@i] == "]"
                @i += 1
                break
              end
              next
            elsif ch == "]"
              @i += 1
              break
            else
              invalid_yaml!("expected ',' or ']' in flow sequence")
            end
          end
          items
        end

        def parse_mapping(depth)
          @i += 1
          out = {}
          skip_ws
          if @i < @len && @chars[@i] == "}"
            @i += 1
            return out
          end
          loop do
            skip_ws
            invalid_yaml!("unterminated flow mapping") if @i >= @len
            key = parse_mapping_key(depth + 1)
            unless key.is_a?(String)
              error!("YAML mapping key must be a plain string", nil)
            end
            if out.key?(key)
              error!("duplicate mapping key", key)
            end
            error!("YAML merge key is not permitted", nil) if key == "<<"
            skip_ws
            invalid_yaml!("expected ':' in flow mapping") unless @i < @len && @chars[@i] == ":"
            @i += 1
            skip_ws
            value =
              if @i < @len && (@chars[@i] == "," || @chars[@i] == "}")
                bump_node!(depth + 1)
                nil
              else
                parse_node(depth + 1)
              end
            out[key] = value
            skip_ws
            invalid_yaml!("unterminated flow mapping") if @i >= @len
            ch = @chars[@i]
            if ch == ","
              @i += 1
              skip_ws
              if @i < @len && @chars[@i] == "}"
                @i += 1
                break
              end
              next
            elsif ch == "}"
              @i += 1
              break
            else
              invalid_yaml!("expected ',' or '}' in flow mapping")
            end
          end
          out
        end

        def parse_mapping_key(depth)
          bump_node!(depth)
          skip_ws
          invalid_yaml!("unexpected end in flow mapping key") if @i >= @len
          tag_name = nil
          anchor_seen = false
          loop do
            ch = @chars[@i]
            if ch == "&"
              m = /\G&([^\s\[\]{},:]+)\s*/.match(@text, @i)
              invalid_yaml!("invalid anchor") unless m
              invalid_yaml!("multiple YAML anchors") if anchor_seen
              anchor_seen = true
              @i = m.end(0)
              next
            elsif ch == "*"
              m = /\G\*([^\s\[\]{},:]+)/.match(@text, @i)
              raise_error("YAML alias is not permitted", m ? m[1] : nil)
            elsif ch == "!"
              m = /\G(![^\s\[\]{},]+)\s*/.match(@text, @i)
              invalid_yaml!("invalid tag") unless m
              invalid_yaml!("multiple YAML tags") unless tag_name.nil?
              tag_name = @owner.flow_normalize_tag(m[1])
              @i = m.end(0)
              next
            end
            break
          end
          raw, quoted = parse_scalar_token
          if tag_name.nil?
            return raw if quoted

            return DataSource.implicit_scalar(raw)
          end
          unless SCALAR_TAGS.include?(tag_name)
            error!("unsupported YAML scalar tag", nil)
          end
          DataSource.resolve_tagged(raw, tag_name)
        end

        def parse_scalar_token
          skip_ws
          ch = @chars[@i]
          if ch == "\""
            return [parse_double, true]
          elsif ch == "'"
            return [parse_single, true]
          end
          start = @i
          while @i < @len
            ch = @chars[@i]
            if ch == "#" && (@i == start || @chars[@i - 1].match?(/\s/))
              break
            end
            break if ch == "," || ch == "]" || ch == "}" || ch == "["
            if ch == "{"
              break
            end
            if ch == ":"
              nxt = @chars[@i + 1]
              break if nxt.nil? || nxt == " " || nxt == "\t" || nxt == "," || nxt == "]" || nxt == "}"
            end
            @i += 1
          end
          raw = (@text[start...@i] || "").strip
          invalid_yaml!("empty scalar in flow collection") if raw.empty?
          @owner.flow_validate_plain_scalar!(raw)
          [raw, false]
        end

        def parse_double
          @i += 1
          out = +""
          closed = false
          while @i < @len
            ch = @chars[@i]
            if ch == "\""
              @i += 1
              closed = true
              break
            elsif ch == "\\"
              @i += 1
              invalid_yaml!("unterminated escape") if @i >= @len
              esc = @chars[@i]
              if YAML_ESCAPES.key?(esc)
                out << YAML_ESCAPES[esc]
                @i += 1
              elsif esc == "x"
                out << read_hex(2)
                @i += 1
              elsif esc == "u"
                out << read_hex(4)
                @i += 1
              elsif esc == "U"
                out << read_hex(8)
                @i += 1
              elsif esc == "\n"
                @i += 1
              else
                invalid_yaml!("unrecognized escape")
              end
            else
              out << ch
              @i += 1
            end
          end
          invalid_yaml!("unterminated double-quoted scalar") unless closed
          out
        end

        def read_hex(count)
          start = @i + 1
          slice = @text[start, count]
          unless slice && slice.length == count && slice.match?(/\A[0-9a-fA-F]+\z/)
            invalid_yaml!("invalid escape sequence")
          end
          code = slice.to_i(16)
          if code > 0x10FFFF || (0xD800..0xDFFF).cover?(code)
            invalid_yaml!("invalid Unicode code point")
          end
          @i += count
          code.chr(Encoding::UTF_8)
        end

        def parse_single
          @i += 1
          out = +""
          closed = false
          while @i < @len
            ch = @chars[@i]
            if ch == "'"
              if @chars[@i + 1] == "'"
                out << "'"
                @i += 2
              else
                @i += 1
                closed = true
                break
              end
            else
              out << ch
              @i += 1
            end
          end
          invalid_yaml!("unterminated single-quoted scalar") unless closed
          out
        end
      end
    end
  end
end
