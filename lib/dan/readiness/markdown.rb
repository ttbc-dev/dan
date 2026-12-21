# frozen_string_literal: true

module Dan
  module Readiness
    # Bounded Markdown interpretation for the v1 built-in readiness rules
    # (docs/readiness-builtins-v1.md). Only the constructs the rules need
    # are interpreted: ATX headings, fenced code blocks, HTML comments,
    # task-list checkboxes and single-line decision items. Everything
    # else is literal issue text and is never executed or evaluated.
    module Markdown
      Line = Data.define(:number, :text, :fenced, :fence_marker)
      Heading = Data.define(:level, :title, :line_number)
      SectionSet = Data.define(:count, :lines)
      TaskItem = Data.define(:state, :content, :line_number)
      ListItem = Data.define(:marker, :content, :line_number)
      DecisionItem = Data.define(:state, :kind, :line_number)

      FENCE_OPEN = /\A {0,3}(\x60{3,}|~{3,})(.*)\z/
      FENCE_CLOSE = /\A {0,3}(\x60{3,}|~{3,})[ \t]*\z/
      ATX_HEADING = /\A {0,3}([#]{1,6})[ \t]+(.*)\z/
      LIST_ITEM = /\A {0,3}([-+*]|\d{1,9}[.)])[ \t]+(.*)\z/
      CHECKBOX = /\A\[([ xX])\](?:[ \t]+(.*))?\z/
      RATIONALE_SEPARATOR = /\.([ \t]+)/

      module_function

      # Scans a body into lines annotated with fence and comment state.
      # Only a line that starts with an HTML comment opens a comment
      # block; a block line that opens or closes it is blanked entirely
      # so trailing text cannot become a heading, and an unclosed block
      # comment extends to the end of the body. A comment that starts
      # after other text is stripped only when it closes on the same
      # line; an unclosed inline marker stays literal text and never
      # hides following lines. Fenced lines are kept for non-empty
      # checks but excluded from structural parsing.
      def scan(body)
        result = []
        fence = nil
        in_comment = false
        split_lines(body).each_with_index do |raw, index|
          text = raw.end_with?("\r") ? raw[0...-1] : raw
          number = index + 1
          if fence
            if closing_fence?(text, fence)
              result << Line.new(number: number, text: text, fenced: true, fence_marker: true)
              fence = nil
            else
              result << Line.new(number: number, text: text, fenced: true, fence_marker: false)
            end
            next
          end
          if in_comment
            in_comment = text.index("-->").nil?
            result << Line.new(number: number, text: "", fenced: false, fence_marker: false)
            next
          end
          opening = opening_fence(text)
          if opening
            fence = opening
            result << Line.new(number: number, text: text, fenced: true, fence_marker: true)
            next
          end
          if starts_with_comment?(text)
            open = text.index("<!--")
            in_comment = comment_end(text, open).nil?
            result << Line.new(number: number, text: "", fenced: false, fence_marker: false)
            next
          end
          stripped = strip_inline_comments(text)
          result << Line.new(number: number, text: stripped, fenced: false, fence_marker: false)
        end
        result
      end

      # Removes only complete <!-- ... --> comments on one line. An
      # unclosed inline opener remains literal so it cannot swallow the
      # rest of the body.
      def strip_inline_comments(text)
        out = +""
        cursor = 0
        loop do
          open = text.index("<!--", cursor)
          return out + text[cursor..] if open.nil?

          close_end = comment_end(text, open)
          return out + text[cursor..] if close_end.nil?

          out << text[cursor...open]
          cursor = close_end
        end
      end

      # Returns the index just after a complete HTML comment starting at
      # open, or nil when it does not close. Empty comments <!--> and
      # <!---> close abruptly and are complete on the same line.
      def comment_end(text, open)
        return open + 5 if text[open, 5] == "<!-->"
        return open + 6 if text[open, 6] == "<!--->"

        close = text.index("-->", open + 4)
        close && close + 3
      end

      def starts_with_comment?(text)
        offset = 0
        while offset < 3 && offset < text.length && text[offset] == " "
          offset += 1
        end
        text[offset, 4] == "<!--"
      end

      def split_lines(body)
        body.split("\n", -1)
      end

      def opening_fence(text)
        matched = FENCE_OPEN.match(text)
        return nil unless matched

        marker = matched[1]
        rest = matched[2]
        return nil if marker.start_with?(96.chr) && rest.include?(96.chr)

        [marker[0], marker.length]
      end

      def closing_fence?(text, fence)
        matched = FENCE_CLOSE.match(text)
        return false unless matched

        marker = matched[1]
        marker[0] == fence[0] && marker.length >= fence[1]
      end

      def heading(line)
        return nil if line.fenced || line.fence_marker

        matched = ATX_HEADING.match(line.text)
        return nil unless matched

        title = strip_closing_hashes(matched[2]).strip
        Heading.new(level: matched[1].length, title: title, line_number: line.number)
      end

      # Removes an optional closing sequence of # characters preceded by
      # a space or tab, using byte-indexed scans from the end so a long
      # whitespace run cannot cause regex backtracking.
      def strip_closing_hashes(content)
        text = content.rstrip
        bytesize = text.bytesize
        hash_start = bytesize
        while hash_start.positive? && text.getbyte(hash_start - 1) == 35
          hash_start -= 1
        end
        return text if hash_start == bytesize
        return text if hash_start.zero?

        preceding = text.getbyte(hash_start - 1)
        return text unless preceding == 32 || preceding == 9

        text.byteslice(0, hash_start).rstrip
      end

      # Returns every matching section's line set. A section extends
      # until the next heading of the same or a higher level. Multiple
      # matching headings are all included, so a later duplicate section
      # cannot hide unresolved content.
      def section_lines(lines, wanted)
        normalized = wanted.strip
        headings = {}
        matches = []
        lines.each_with_index do |line, index|
          parsed = heading(line)
          next unless parsed

          headings[index] = parsed
          matches << [index, parsed] if parsed.title.casecmp?(normalized)
        end
        return SectionSet.new(count: 0, lines: [].freeze) if matches.empty?

        selected = {}
        matches.each do |start_index, parsed|
          cursor = start_index + 1
          while cursor < lines.length
            next_heading = headings[cursor]
            break if next_heading && next_heading.level <= parsed.level

            selected[cursor] = lines[cursor]
            cursor += 1
          end
        end
        ordered = selected.keys.sort.map { |index| selected[index] }.freeze
        SectionSet.new(count: matches.length, lines: ordered)
      end

      # Lines that can carry structure: not fenced, not a fence marker
      # and not a heading.
      def structural_lines(lines)
        lines.select do |line|
          !line.fenced && !line.fence_marker && heading(line).nil?
        end
      end

      # Lines with visible content for non_empty_section: any non-blank
      # text that is not a heading or a stripped comment.
      def non_empty_lines(lines)
        lines.select do |line|
          heading(line).nil? && !line.text.strip.empty?
        end
      end

      def list_item(line)
        return nil if line.fenced || line.fence_marker

        matched = LIST_ITEM.match(line.text)
        return nil unless matched

        ListItem.new(marker: matched[1], content: matched[2].strip, line_number: line.number)
      end

      def checkbox(content)
        matched = CHECKBOX.match(content)
        return nil unless matched

        state = matched[1] == " " ? :unchecked : :checked
        rest = (matched[2] || "").strip
        [state, rest]
      end

      def task_items(lines)
        items = []
        structural_lines(lines).each do |line|
          item = list_item(line)
          next unless item

          box = checkbox(item.content)
          next unless box

          items << TaskItem.new(state: box[0], content: box[1], line_number: item.line_number)
        end
        items
      end

      # Parses decision entries from section lines. Any non-blank,
      # non-comment, non-heading content is a decision entry so prose
      # cannot silently pass; only an exact None marker is ignored.
      def decision_items(lines, require_rationale:)
        items = []
        structural_lines(lines).each do |line|
          text = line.text.strip
          next if text.empty?
          next if none_marker?(text)

          item = list_item(line)
          if item.nil?
            items << DecisionItem.new(state: :unresolved, kind: "not_checklist_item", line_number: line.number)
            next
          end
          box = checkbox(item.content)
          if box.nil?
            items << DecisionItem.new(state: :unresolved, kind: "missing_checkbox", line_number: line.number)
            next
          end
          if box[0] == :unchecked
            items << DecisionItem.new(state: :unresolved, kind: "unchecked", line_number: line.number)
            next
          end
          kind = checked_decision_kind(box[1], require_rationale)
          if kind.nil?
            items << DecisionItem.new(state: :resolved, kind: nil, line_number: line.number)
          else
            items << DecisionItem.new(state: :unresolved, kind: kind, line_number: line.number)
          end
        end
        items
      end

      def none_marker?(text)
        lowered = text.downcase
        lowered == "none" || lowered == "none."
      end

      def checked_decision_kind(content, require_rationale)
        annotation = annotation_part(content)
        return "missing_chosen_option" if annotation.nil?
        return nil unless require_rationale

        split = split_rationale(annotation)
        return "missing_rationale" if split.nil?
        return "missing_chosen_option" if split[0].empty?
        return "missing_rationale" if split[1].empty?

        nil
      end

      # Splits at the first em dash without backtracking regexes.
      def annotation_part(content)
        before, separator, after = content.partition("\u2014")
        return nil if separator.empty?

        annotation = after.strip
        return nil if before.strip.empty? || annotation.empty?

        annotation
      end

      # Finds the first period followed by whitespace using a linear
      # scan; the chosen option and rationale must both be non-empty.
      def split_rationale(annotation)
        matched = RATIONALE_SEPARATOR.match(annotation)
        return nil if matched.nil?

        option = annotation[0...matched.begin(0)].strip
        rationale = annotation[matched.end(0)..].strip
        [option, rationale]
      end
    end

  end
end
