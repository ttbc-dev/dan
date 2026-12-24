# frozen_string_literal: true

require_relative "../domain/identity"
require_relative "../domain/issue"
require_relative "../policy/data_source"
require_relative "../schema"
require_relative "../schema/canonical_json"
require_relative "wire"

module Dan
  module Taisan
    # Pure request/response semantics for the bounded Taisan selector
    # executable (docs/taisan-selector-v1.md). No streams, files, clocks,
    # processes or environment: the adapter boundary supplies already-read
    # request bytes and a clock, and the executable writes only the encoded
    # response it returns.
    module Selector
      MAX_REQUEST_BYTES = 1_048_576
      MAX_RESPONSE_BYTES = 4_194_304
      MAX_STDERR_BYTES = 16_384
      MAX_DEADLINE_AHEAD_MS = 300_000
      MAX_CONTAINER_DEPTH = 16
      MAX_REQUEST_NODES = 131_072

      # Parsed request or the first bounded failure code plus a safe
      # request_id candidate for failure echo (nil when not parsed).
      Parsed = Data.define(:request, :failure_code, :request_id_hint)

      # Absolute monotonic deadline in seconds derived once from the
      # request deadline_unix_ms.
      Deadline = Data.define(:monotonic_deadline) do
        def expired?(clock)
          clock.monotonic >= monotonic_deadline
        end
      end

      DeadlineCheck = Data.define(:deadline, :failure_code)

      CandidateBuild = Data.define(:candidates, :failure_code)

      module_function

      # Strict request validation in the frozen wire-mapping order:
      # byte bound, JSON grammar, root object, version, capability, pinned
      # schema, normative byte bounds, nesting depth and cross-field
      # exclusion checks. Empty input is invalid_request, not valid JSON.
      def parse_request(bytes)
        invalid = Parsed.new(request: nil, failure_code: "invalid_request", request_id_hint: nil)
        return invalid unless bytes.is_a?(String)
        if bytes.bytesize > MAX_REQUEST_BYTES
          return Parsed.new(request: nil, failure_code: "input_limit", request_id_hint: nil)
        end
        return invalid if bytes.empty?

        utf8 = bytes.dup.force_encoding(Encoding::UTF_8)
        return invalid unless utf8.valid_encoding?
        return invalid if utf8.start_with?("\uFEFF")

        data =
          begin
            Policy::DataSource.load_json(
              bytes, max_bytes: MAX_REQUEST_BYTES, max_nodes: MAX_REQUEST_NODES
            )
          rescue Schema::Error
            return invalid
          end
        return invalid unless data.is_a?(Hash)

        hint = data["request_id"]
        if data["protocol_version"] != Wire::PROTOCOL_VERSION
          return Parsed.new(request: nil, failure_code: "unsupported_version", request_id_hint: hint)
        end
        capabilities = data["capabilities"]
        unless capabilities.is_a?(Array) && capabilities == Wire::CAPABILITIES
          return Parsed.new(request: nil, failure_code: "unsupported_capability", request_id_hint: hint)
        end
        return failure_parsed(hint, "invalid_request") unless Wire.request_valid?(data)
        return failure_parsed(hint, "input_limit") unless Wire.request_within_byte_bounds?(data)
        return failure_parsed(hint, "invalid_request") unless Wire.request_grammar_valid?(data)
        return failure_parsed(hint, "invalid_request") if container_depth_exceeded?(data)
        return failure_parsed(hint, "invalid_request") unless exclusions_valid?(data)

        Parsed.new(request: data, failure_code: nil, request_id_hint: hint)
      rescue StandardError
        Parsed.new(request: nil, failure_code: "invalid_request", request_id_hint: nil)
      end

      def failure_parsed(hint, code)
        Parsed.new(request: nil, failure_code: code, request_id_hint: hint)
      end

      # True when JSON container nesting (root container is depth 1)
      # exceeds the protocol's 16-container bound.
      def container_depth_exceeded?(node, depth = 0)
        case node
        when Hash
          current = depth + 1
          return true if current > MAX_CONTAINER_DEPTH

          node.each_value do |value|
            return true if container_depth_exceeded?(value, current)
          end
          false
        when Array
          current = depth + 1
          return true if current > MAX_CONTAINER_DEPTH

          node.each do |value|
            return true if container_depth_exceeded?(value, current)
          end
          false
        else
          false
        end
      end

      # Exclusion scoped identities must be unique (even with differing
      # display metadata) and every excluded repository must belong to the
      # request's repository scope.
      def exclusions_valid?(request)
        repositories = {}
        request["repositories"].each do |repo|
          repositories[[repo["host"], repo["repository"]]] = true
        end
        seen = {}
        request["excluded_sources"].each do |entry|
          repo = entry["repository"]
          key = [repo["host"], repo["repository"]]
          return false unless repositories.key?(key)

          identity = [repo["host"], repo["repository"], entry["issue"]]
          return false if seen.key?(identity)

          seen[identity] = true
        end
        true
      end

      # Converts request exclusions into caller exclusion IssueRefs. A
      # Taisan exclusion names a source by the wire identity the selector
      # emits (the positive decimal display_number) or by Dan's opaque
      # snapshot identity. Decimal wire identities are resolved to the
      # observed snapshot issue's internal scoped identity so exclusion
      # matching, record verification and replay keep using Dan's opaque
      # identity; the entry's display_number metadata is preserved. An
      # entry that matches no observed issue is retained verbatim so an
      # opaque identity still matches a snapshot issue carrying it.
      # Entries resolving to the same internal identity are merged only
      # when their display_number metadata is compatible; conflicting
      # non-null display numbers are kept as duplicate refs so the
      # Selection::Service duplicate-identity check rejects the request
      # fail-closed instead of silently dropping a number match.
      def exclusions_for(request, snapshot)
        unless request.is_a?(Hash) && snapshot.is_a?(Domain::Snapshot)
          raise ArgumentError, "request must be a Hash and snapshot a Domain::Snapshot"
        end

        observed = {}
        wire_aliases = {}
        snapshot.issues.each do |issue|
          repository = issue.identity.repository
          scope = [repository.host, repository.repository]
          internal = issue.identity.issue
          observed[[scope, internal]] = true
          wire = Wire.taisan_issue_identity(issue)
          next if wire.nil? || wire == internal

          (wire_aliases[[scope, wire]] ||= {})[internal] = true
        end

        resolved = {}
        conflicts = []
        request["excluded_sources"].each do |entry|
          repository = entry["repository"]
          host = repository["host"]
          repository_id = repository["repository"]
          scope = [host, repository_id]
          wire_issue = entry["issue"]
          identities = []
          identities << wire_issue if observed.key?([scope, wire_issue])
          aliased = wire_aliases[[scope, wire_issue]]
          identities.concat(aliased.keys.sort) unless aliased.nil?
          identities << wire_issue if identities.empty?

          identities.uniq.each do |identity_issue|
            identity = Domain::IssueIdentity.new(
              repository: Domain::RepositoryRef.new(
                host: host, repository: repository_id
              ),
              issue: identity_issue
            )
            existing = resolved[identity]
            display_number = entry["display_number"]
            ref = Domain::IssueRef.new(
              identity: identity, display_number: display_number
            )
            if existing.nil?
              resolved[identity] = ref
            elsif existing.display_number.nil?
              resolved[identity] = ref unless display_number.nil?
            elsif !display_number.nil? && existing.display_number != display_number
              conflicts << ref
            end
          end
        end
        combined = resolved.values
        conflicts.each { |ref| combined << ref }
        combined.freeze
      end

      # Scope must match exactly: the configured source observation cannot
      # supply unrequested repositories or omit requested ones.
      def scope_matches?(snapshot, request)
        snapshot_keys = snapshot.scope.map do |repo|
          [repo.host, repo.repository]
        end.sort
        request_keys = request["repositories"].map do |repo|
          [repo["host"], repo["repository"]]
        end.sort
        snapshot_keys == request_keys
      end

      # Converts deadline_unix_ms to one monotonic deadline. Already
      # expired/at-now yields deadline_exceeded; a deadline more than
      # 300,000 ms ahead violates the protocol bound (invalid_request).
      def deadline_for(deadline_unix_ms, clock)
        wall = clock.wall_ms
        monotonic = clock.monotonic
        return DeadlineCheck.new(deadline: nil, failure_code: "deadline_exceeded") if deadline_unix_ms <= wall
        if deadline_unix_ms - wall > MAX_DEADLINE_AHEAD_MS
          return DeadlineCheck.new(deadline: nil, failure_code: "invalid_request")
        end

        remaining_ms = deadline_unix_ms - wall
        monotonic_deadline = monotonic + remaining_ms / 1000.0
        DeadlineCheck.new(
          deadline: Deadline.new(monotonic_deadline: monotonic_deadline),
          failure_code: nil
        )
      end

      # Maps the shared SelectionService selected candidates in rank order
      # onto singleton Taisan proposals. Any proposal failure fails the
      # complete invocation, never emitting a partial candidate list.
      def candidates_for(record:, snapshot:, request:, registry:)
        issues = {}
        snapshot.issues.each { |issue| issues[issue.identity] = issue }
        built = []
        record.candidates.each do |candidate|
          issue = issues[candidate.issue.identity]
          if issue.nil?
            return CandidateBuild.new(candidates: nil, failure_code: "internal_error")
          end

          result = Wire.propose(
            issue: issue, request: request, registry: registry, snapshot: snapshot
          )
          unless result.failure_code.nil?
            return CandidateBuild.new(candidates: nil, failure_code: result.failure_code)
          end

          built << result.candidate
        end
        CandidateBuild.new(candidates: built, failure_code: nil)
      end

      # Decimal wire id for the opaque integer policy_revision retained in
      # the selection record. No String#to_s (core display-string gate).
      def revision_text(value)
        return "0" if value.zero?

        out = +""
        value.abs.digits.reverse_each { |digit| out << (48 + digit).chr }
        out
      end

      def valid_response?(response)
        Schema.check("taisan.selector-protocol/v1", response).empty? &&
          !container_depth_exceeded?(response)
      rescue Schema::Error
        false
      end

      def encode_response(response)
        Schema::CanonicalJson.emit(response) + "\n"
      end

      # One bounded failure response with a fixed redacted message. The
      # caller-supplied request_id is echoed only when Wire considers it a
      # safe bounded wire id; otherwise request_id is null.
      def failure_text(request_id_hint, code)
        safe_code = Wire::FAILURE_CODES.include?(code) ? code : "internal_error"
        response = Wire.failure_response(request_id: request_id_hint, code: safe_code)
        if valid_response?(response)
          encode_response(response)
        else
          encode_response(Wire.failure_response(request_id: nil, code: "internal_error"))
        end
      rescue StandardError
        encode_response(Wire.failure_response(request_id: nil, code: "internal_error"))
      end
    end
  end
end
