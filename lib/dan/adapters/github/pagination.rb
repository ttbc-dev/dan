# frozen_string_literal: true

require_relative "mapping"

module Dan
  module Adapters
    module GitHub
      # Pure pagination-header parsing for the GitHub observation adapter
      # (docs/github-observation-v1.md). No network, process, environment,
      # clock or filesystem access.
      #
      # REST: the Link header's rel="next" URL is authoritative and may
      # carry a cursor parameter; it is returned verbatim for the adapter
      # to validate and follow. A header that cannot be parsed, or that
      # carries more than one next link, fails closed instead of silently
      # ending pagination and truncating the backlog.
      #
      # GraphQL: pageInfo.hasNextPage must be a boolean; a true value
      # requires a bounded non-empty endCursor string.
      module Pagination
        LINK_TARGET = /\A\s*<([^>]*)>/.freeze
        # RFC 7230 token characters for link-param names/values. The
        # backtick (a valid tchar) is built via 96.chr because a literal
        # backtick in source trips the bootstrap metaprogramming scan.
        PARAM_CHARS = "A-Za-z0-9!#$%&'*+.^_|~" + 96.chr + "-"
        LINK_PARAM = Regexp.new(
          "\\A\\s*;\\s*([" + PARAM_CHARS + "]+)\\s*=\\s*" \
          "(?:\"((?:[^\"\\\\]|\\\\.)*)\"|([" + PARAM_CHARS + "]+))\\s*"
        ).freeze
        NEXT_REL = "next"
        CONTROL_CHARS = /[\u0000-\u001f\u007f-\u009f]/.freeze
        REL_REG_NAME = /\A[A-Za-z0-9.-]+\z/.freeze
        REL_URI = /\A[A-Za-z][A-Za-z0-9+.-]*:[^\s]+\z/.freeze
        REL_PARAM = "rel"
        private_constant :LINK_TARGET, :PARAM_CHARS, :LINK_PARAM, :NEXT_REL,
                         :CONTROL_CHARS, :REL_REG_NAME, :REL_URI, :REL_PARAM

        module_function

        # Parses one Link header value. Returns Mapping::Result whose value
        # is the next-page URL String or nil when the read has no next page.
        def next_link(header)
          return Mapping.success(nil) if header.nil?
          return Mapping.failure("source_unavailable", "malformed_link") unless header.is_a?(String)

          # The header may carry non-ASCII bytes under a binary tag or a
          # non-ASCII-compatible encoding (for example UTF-16LE): the
          # UTF-8 regexps below would raise Encoding::CompatibilityError
          # on such a string. View it as UTF-8 first and fail closed on
          # invalid bytes, so a malformed Link header always yields
          # malformed_link instead of an exception.
          utf8 = Mapping.utf8_view(header)
          return Mapping.failure("source_unavailable", "malformed_link") if utf8.nil?
          # A present-but-empty header is malformed evidence, not a final
          # page: an absent header ends pagination, a corrupt one must not
          # silently truncate the backlog.
          return Mapping.failure("source_unavailable", "malformed_link") if utf8.strip.empty?
          # Only SP/HTAB is legal whitespace in a Link header (RFC 7230
          # OWS): other control bytes are corruption wherever they sit —
          # a stray VT between parts would otherwise be absorbed by the
          # grammar's \s* and swallowed. HTAB stays allowed so a header
          # using tab as OWS still parses.
          return Mapping.failure("source_unavailable", "malformed_link") if CONTROL_CHARS.match?(utf8.delete("\t"))

          next_urls = []
          link_parts(utf8).each do |part|
            target = LINK_TARGET.match(part)
            return Mapping.failure("source_unavailable", "malformed_link") if target.nil?

            # RFC 8288 link-param grammar: `; name BWS = BWS ( token |
            # quoted-string )` repeated — extra parameters before or
            # after rel are legal, as is whitespace around `=`. A part
            # that cannot be consumed by that grammar is malformed.
            url = target[1]
            rel_token = nil
            rest = target.post_match
            until rest.empty?
              param = LINK_PARAM.match(rest)
              return Mapping.failure("source_unavailable", "malformed_link") if param.nil?

              # rel is case-insensitive and MUST NOT appear twice per
              # link-value; later occurrences are ignored (RFC 8288 3.3).
              rel_token = param[2].nil? ? param[3] : param[2] if
                rel_token.nil? && param[1].downcase == REL_PARAM
              rest = param.post_match
            end
            return Mapping.failure("source_unavailable", "malformed_link") if rel_token.nil?

            # HTAB survives the header-level check as legal OWS, but a
            # tab inside a part's URL or rel token is still corruption:
            # letting it pass as "a different rel" or an ignored URL
            # would swallow upstream corruption.
            if CONTROL_CHARS.match?(url) || CONTROL_CHARS.match?(rel_token)
              return Mapping.failure("source_unavailable", "malformed_link")
            end

            # RFC 8288 defines rel as one or more relation types — each
            # a registered name (ALPHA/DIGIT/-/.) or an absolute URI in
            # ASCII: an empty, whitespace-only or otherwise invalid value
            # is malformed evidence, not "a different rel" that ends
            # pagination (a non-ASCII byte like NBSP is already outside
            # both grammars).
            rels = rel_token.split(/\s+/)
            malformed_rel = rels.empty? || rels.any? do |rel|
              !rel.ascii_only? || !(REL_REG_NAME.match?(rel) || REL_URI.match?(rel))
            end
            return Mapping.failure("source_unavailable", "malformed_link") if malformed_rel

            # RFC 8288 section 3.3: registered relation types compare
            # case-insensitively, so rel="Next"/"NEXT" must follow the
            # next page too — case-sensitive matching would silently
            # truncate the backlog.
            next_urls << url if rels.any? { |rel| rel.downcase == NEXT_REL }
          end
          return Mapping.failure("source_unavailable", "malformed_link") if next_urls.length > 1

          url = next_urls.first
          return Mapping.success(nil) if url.nil?
          return Mapping.failure("source_unavailable", "malformed_link") if url.empty?

          Mapping.success(url)
        end

        # Parses one GraphQL pageInfo object. Returns Mapping::Result whose
        # value is the endCursor String to continue with, or nil when
        # hasNextPage is false.
        def next_cursor(page_info)
          unless page_info.is_a?(Hash)
            return Mapping.failure("source_unavailable", "malformed_page_info")
          end

          has_next = page_info["hasNextPage"]
          unless has_next == true || has_next == false
            return Mapping.failure("source_unavailable", "malformed_page_info")
          end
          return Mapping.success(nil) unless has_next

          cursor = Mapping.utf8_id(page_info["endCursor"])
          return Mapping.failure("source_unavailable", "malformed_page_info") unless cursor

          Mapping.success(cursor)
        end

        # Splits the header into link-values on top-level commas only —
        # a comma inside a quoted-string parameter value (which RFC 8288
        # allows, including ", <") or inside the angle-bracket
        # URI-Reference (commas are legal RFC 3986 sub-delims there)
        # does not separate parts. Inside <...> nothing but the closing
        # bracket is special; an unclosed bracket leaves the part to the
        # LINK_TARGET grammar, which fails closed.
        def link_parts(utf8)
          parts = []
          current = +""
          in_quote = false
          in_angle = false
          escaped = false
          utf8.each_char do |char|
            if escaped
              escaped = false
            elsif in_quote
              if char == "\\"
                escaped = true
              elsif char == "\""
                in_quote = false
              end
            elsif in_angle
              in_angle = false if char == ">"
            elsif char == "\""
              in_quote = true
            elsif char == "<"
              in_angle = true
            elsif char == ","
              parts << current
              current = +""
              next
            end
            current << char
          end
          parts << current
          parts
        end
      end
    end
  end
end
