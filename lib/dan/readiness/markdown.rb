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
      CLOSING_HASHES = /[ \t]+#+[ \t]*\z/
      LIST_ITEM = /\A {0,3}([-+*]|\d{1,9}[.)])[ \t]+(.*)\z/
      CHECKBOX = /\A\[([ xX])\](?:[ \t]+(.*))?\z/
      ANNOTATION = /\A(.+?)[ \t]*\u2014[ \t]*(.+)\z/
      RATIONALE = /\A(.+?)\.([ \t]+)(.+)\z/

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
            _stripped, in_comment = strip_comments(text, true)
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
            _stripped, in_comment = strip_comments(text, false)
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
        rest = text
        loop do
          open = rest.index("<!--")
          return out + rest if open.nil?

          close = rest.index("-->", open + 4)
          return out + rest if close.nil?

          out << rest[0...open]
          rest = rest[(close + 3)..] || ""
        end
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

      def strip_comments(text, in_comment)
        out = +""
        rest = text
        loop do
          if in_comment
            close = rest.index("-->")
            return [out, true] if close.nil?

            rest = rest[(close + 3)..] || ""
            in_comment = false
          else
            open = rest.index("<!--")
            return [out + rest, false] if open.nil?

            out << rest[0...open]
            rest = rest[(open + 4)..] || ""
            in_comment = true
          end
        end
      end

      def heading(line)
        return nil if line.fenced || line.fence_marker

        matched = ATX_HEADING.match(line.text)
        return nil unless matched

        title = matched[2].sub(CLOSING_HASHES, "").strip
        Heading.new(level: matched[1].length, title: title, line_number: line.number)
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
        matched = ANNOTATION.match(content)
        return "missing_chosen_option" unless matched

        annotation = matched[2].strip
        return "missing_chosen_option" if annotation.empty?
        return nil unless require_rationale

        split = RATIONALE.match(annotation)
        return "missing_rationale" unless split

        option = split[1].strip
        rationale = split[3].strip
        return "missing_chosen_option" if option.empty?
        return "missing_rationale" if rationale.empty?

        nil
      end
    end

  end
end
