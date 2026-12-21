# frozen_string_literal: true

module Dan
  module Dependency
    # Reference-token scanning for dependency extraction
    # (docs/dependency-extraction-v1.md). Only three token forms are
    # dependency references: a bare display number (#N) within the source
    # repository, a repository-qualified number (owner/repo#N) and a
    # GitHub issue URL. Everything else is literal issue text and is
    # never interpreted. A digit run that fails the bounded grammar
    # (zero, or wider than the digit bound) is a malformed reference
    # attempt: it is retained as evidence, never resolved and never
    # silently dropped.
    module Reference
      # kind is :reference (bounded, well-formed) or :malformed (a
      # reference attempt failing the bounded grammar). repository is nil
      # for bare tokens, meaning the source issue's own repository. raw
      # retains the exact token text as evidence.
      Token = Data.define(:kind, :host, :repository, :number, :raw)

      MAX_NUMBER = 9_999_999_999
      MAX_NUMBER_DIGITS = 10

      # Deliberately linear patterns over bounded issue text; no
      # backtracking nests. The lookbehinds keep word boundaries out of
      # regex counting: an identifier character, dot, slash, hyphen or
      # another hash before the token means it is literal text. The
      # designator classes carry no length cap of their own: the frozen
      # grammar bounds them by character set only, and an over-long raw
      # token is handled by the retention bound in Extract.
      URL = %r@(?<![A-Za-z0-9_./-])https://([A-Za-z0-9.-]+)/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/issues/([0-9]+)@
      QUALIFIED = %r@(?<![A-Za-z0-9_./#-])([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)\#([0-9]+)@
      BARE = %r@(?<![A-Za-z0-9_./#-])\#([0-9]+)@

      # Ordered by precedence: a URL match consumes its span first, then
      # qualified tokens, then bare ones.
      PATTERNS = [URL, QUALIFIED, BARE].freeze
      private_constant :PATTERNS

      module_function

      # Scans one line of issue text into tokens ordered by position.
      # Earlier-pattern matches win overlapping spans, so the owner/repo
      # part of a qualified token is never re-scanned as a bare token.
      def scan(text, source_host)
        matches = []
        PATTERNS.each_with_index do |pattern, precedence|
          cursor = 0
          while (matched = pattern.match(text, cursor))
            matches << [matched.begin(0), precedence, matched]
            cursor = matched.end(0)
          end
        end
        matches.sort!
        tokens = []
        accepted_end = -1
        matches.each do |entry|
          begin_at = entry[0]
          matched = entry[2]
          next if begin_at < accepted_end

          tokens << token_for(entry[1], matched, source_host)
          accepted_end = matched.end(0)
        end
        tokens
      end

      def token_for(precedence, matched, source_host)
        if precedence.zero?
          build(matched[0], matched[1], matched[2] + "/" + matched[3], matched[4])
        elsif precedence == 1
          build(matched[0], source_host, matched[1] + "/" + matched[2], matched[3])
        else
          build(matched[0], source_host, nil, matched[1])
        end
      end

      # A digit run is a reference only when it fits the bounded grammar:
      # at least 1 and at most 10 digits, with no leading zero (a leading
      # zero is never normalized into a different number). Longer runs,
      # zero and leading-zero runs are malformed attempts and are retained
      # as evidence instead.
      def build(raw, token_host, repository, digits)
        number = bounded_number(digits)
        if number
          Token.new(kind: :reference, host: token_host, repository: repository, number: number, raw: raw.freeze)
        else
          Token.new(kind: :malformed, host: token_host, repository: repository, number: nil, raw: raw.freeze)
        end
      end

      def bounded_number(digits)
        return nil if digits.length > MAX_NUMBER_DIGITS
        return nil if digits.length > 1 && digits.start_with?("0")

        value = digits.to_i
        return nil unless value >= 1

        value
      end
    end
  end
end
