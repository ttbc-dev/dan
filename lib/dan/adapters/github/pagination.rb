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
        private_constant :LINK_PART, :LINK_SEPARATOR, :NEXT_REL, :CONTROL_CHARS

        module_function

        # Parses one Link header value. Returns Mapping::Result whose value
        # is the next-page URL String or nil when the read has no next page.
        def next_link(header)
          return Mapping.success(nil) if header.nil?
          return Mapping.failure("source_unavailable", "malformed_link") unless header.is_a?(String)
          return Mapping.success(nil) if header.strip.empty?

          next_urls = []
          header.split(LINK_SEPARATOR).each do |part|
            matched = LINK_PART.match(part)
            return Mapping.failure("source_unavailable", "malformed_link") if matched.nil?

            rels = (matched[2] || matched[3]).split(/\s+/)
            next_urls << matched[1] if rels.include?(NEXT_REL)
          end
          return Mapping.failure("source_unavailable", "malformed_link") if next_urls.length > 1

          url = next_urls.first
          return Mapping.success(nil) if url.nil?
          # The header may carry non-ASCII bytes under a binary encoding
          # tag; CONTROL_CHARS is a UTF-8 regexp and matching it against
          # such a string would raise Encoding::CompatibilityError. View
          # the URL as UTF-8 first and fail closed on invalid bytes, so a
          # malformed Link header always yields malformed_link instead of
          # an exception.
          utf8 = url.dup.force_encoding(Encoding::UTF_8)
          if utf8.empty? || !utf8.valid_encoding? || CONTROL_CHARS.match?(utf8)
            return Mapping.failure("source_unavailable", "malformed_link")
          end

          Mapping.success(utf8)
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

          cursor = page_info["endCursor"]
          unless Mapping.valid_id?(cursor)
            return Mapping.failure("source_unavailable", "malformed_page_info")
          end

          Mapping.success(cursor)
        end
      end
    end
  end
end
