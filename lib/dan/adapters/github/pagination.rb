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
        LINK_PART = /\A\s*<([^>]*)>\s*;\s*rel=(?:"([^"]*)"|([A-Za-z0-9_-]+))\s*\z/.freeze
        LINK_SEPARATOR = /,\s*(?=<)/.freeze
        NEXT_REL = "next"
        CONTROL_CHARS = /[\u0000-\u001f\u007f-\u009f]/.freeze
        REL_REG_NAME = /\A[A-Za-z0-9.-]+\z/.freeze
        REL_URI = /\A[A-Za-z][A-Za-z0-9+.-]*:[^\s]+\z/.freeze
        private_constant :LINK_PART, :LINK_SEPARATOR, :NEXT_REL, :CONTROL_CHARS, :REL_REG_NAME, :REL_URI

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
          utf8.split(LINK_SEPARATOR).each do |part|
            matched = LINK_PART.match(part)
            return Mapping.failure("source_unavailable", "malformed_link") if matched.nil?

            # HTAB survives the header-level check as legal OWS, but a
            # tab inside a part's URL or rel token is still corruption:
            # letting it pass as "a different rel" or an ignored URL
            # would swallow upstream corruption.
            rel_token = matched[2] || matched[3]
            if CONTROL_CHARS.match?(matched[1]) || CONTROL_CHARS.match?(rel_token)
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
            next_urls << matched[1] if rels.any? { |rel| rel.downcase == NEXT_REL }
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
      end
    end
  end
end
