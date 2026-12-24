# frozen_string_literal: true

require_relative "../domain/issue"
require_relative "../domain/snapshot"
require_relative "../schema"
require_relative "../schema/canonical_json"
require_relative "../policy/loader"

module Dan
  module Taisan
    # Pure Dan -> Taisan Selector Protocol v1 wire mapping
    # (docs/taisan-wire-mapping-v1.md). No network, process, environment,
    # clock access or direct filesystem I/O: the only file reads are the
    # frozen schema documents loaded through Dan::Schema and the stdlib
    # digest lazy require. Request/response framing and stdio belong to
    # the selector executable (issue #18). Wire shapes follow the pinned
    # Taisan schema (schemas/taisan.selector-protocol.v1.schema.json).
    module Wire
      PROTOCOL_VERSION = "1"
      CAPABILITIES = ["grouped_sources_v1"].freeze
      ISSUE_DIGEST_TAG = "s1-issue-v1:"
      PROPOSAL_TAG = "proposal-v1:"

      INTENT_MAX_BYTES = 16_384
      MAX_CONSTRAINTS = 64
      MAX_CANDIDATES = 32
      FAILURE_MESSAGE_MAX_BYTES = 256
      REQUEST_ID_MAX_BYTES = 512
      TASK_STRING_MAX_BYTES = 4_096
      ARGV_TOTAL_MAX_BYTES = 16_384
      PERMISSION_MAX_BYTES = 128
      DISPLAY_NUMBER_MAX = 18_446_744_073_709_551_615
      WRITABLE_PATH_MAX_BYTES = 512

      FAILURE_CODES = %w[
        invalid_request unsupported_version unsupported_capability
        input_limit member_limit source_unavailable authentication_failed
        deadline_exceeded internal_error
      ].freeze

      # Fixed, bounded, redacted failure explanations (no secrets, source
      # bodies or raw child errors).
      FAILURE_MESSAGES = {
        "invalid_request" => "The selector request or its policy revision is invalid.",
        "unsupported_version" => "The selector protocol version is not supported.",
        "unsupported_capability" => "The selector capability set is not supported.",
        "input_limit" => "The selector input exceeds a configured bound.",
        "member_limit" => "A complete candidate cannot fit the response bounds.",
        "source_unavailable" => "Required source facts could not be collected.",
        "authentication_failed" => "Source-read authentication is unavailable.",
        "deadline_exceeded" => "The selection deadline was reached.",
        "internal_error" => "The selector could not complete the selection."
      }.freeze

      CONTROL_CHARS = /[\u0000-\u001f\u007f-\u009f]/.freeze
      TIMESTAMP = /\A([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.[0-9]{1,9})?Z\z/.freeze
      # Unicode White_Space edges: String#strip is ASCII-only and the
      # purity gate forbids \p{Space}, so the White_Space code points are
      # listed explicitly.
      LEADING_WHITESPACE = /\A[\u0009-\u000d\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]+/.freeze
      TRAILING_WHITESPACE = /[\u0009-\u000d\u0020\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]+\z/.freeze
      private_constant :CONTROL_CHARS, :TIMESTAMP, :LEADING_WHITESPACE, :TRAILING_WHITESPACE

      # Resolved policy revision: the validated effective selection policy
      # plus task defaults, or the failure code that rejects the request.
      Resolution = Data.define(:policy, :failure_code)

      # Mapping result for one candidate: the wire candidate hash, or the
      # failure code (with an internal detail for diagnostics).
      CandidateResult = Data.define(:candidate, :failure_code, :detail)

      EMPTY_STRINGS = [].freeze
      private_constant :EMPTY_STRINGS

      module_function

      # Canonical issue-content digest: SHA-256 over 's1-issue-v1:' plus
      # title, a line feed and body (Taisan workloop_core::issue_content_digest).
      def issue_content_digest(title, body)
        unless title.is_a?(String) && body.is_a?(String)
          raise ArgumentError, "title and body must be Strings"
        end

        require "digest"
        Digest::SHA256.hexdigest(ISSUE_DIGEST_TAG + title + "\n" + body)
      end

      # Deterministic task intent for one candidate, derived from its
      # normalized facts: the issue title with control characters folded
      # to single spaces and trimmed; when that is empty, a deterministic
      # identity-based sentence. Always 1..16384 bytes with a
      # non-whitespace character and no control characters.
      def intent_for(issue)
        raise ArgumentError, "issue must be a Domain::Issue" unless issue.is_a?(Domain::Issue)

        if issue.title.is_a?(String)
          folded = fold_control_characters(issue.title)
          # String#strip is ASCII-only; the intent contract requires a
          # non-whitespace character, so trim Unicode White_Space too.
          trimmed = folded.sub(LEADING_WHITESPACE, "").sub(TRAILING_WHITESPACE, "")
          return trimmed unless trimmed.empty?
        end
        fallback_intent(issue)
      end

      # Constraints for one task: sorted distinct by UTF-8 bytes,
      # including every request task_constraints entry plus the policy
      # revision's task defaults. Entries are retagged UTF-8 before
      # dedupe so identical bytes under different encoding tags cannot
      # survive uniq and reach the wire as duplicates.
      def constraints_for(request_constraints, defaults = EMPTY_STRINGS)
        string_list!(request_constraints, "request_constraints")
        string_list!(defaults, "defaults")
        (request_constraints + defaults).map { |s| private_copy(s) }.uniq.sort.freeze
      end

      # Permission declaration: sorted distinct by UTF-8 bytes, equal to
      # the request's permission set (provenance, not a grant). The same
      # pre-dedupe UTF-8 retag as constraints_for applies.
      def permissions_for(request_permissions)
        string_list!(request_permissions, "request_permissions")
        request_permissions.map { |s| private_copy(s) }.uniq.sort.freeze
      end

      # Taisan-facing source-binding issue identity: Taisan's GitHub adapter
      # parses the source issue id as a positive decimal u64 (read_issue), so
      # the wire carries the captured display_number in decimal while the
      # snapshot keeps its opaque internal identity (for GitHub, the
      # node_id). nil when no usable display number was observed.
      def taisan_issue_identity(issue)
        number = issue.display_number
        return nil unless number.is_a?(Integer) &&
                          number >= 1 && number <= DISPLAY_NUMBER_MAX

        decimal_digits(number)
      end

      # Singleton source record for one candidate issue: scoped identity
      # with required nullable display_number, exact revision and the
      # retained s1-issue-v1 content_digest.
      def sources_for(issue)
        raise ArgumentError, "issue must be a Domain::Issue" unless issue.is_a?(Domain::Issue)

        identity = taisan_issue_identity(issue)
        if identity.nil?
          raise ArgumentError, "issue has no usable display number for a Taisan source identity"
        end

        repository = issue.identity.repository
        [
          {
            "issue" => {
              "repository" => {
                "host" => private_copy(repository.host),
                "repository" => private_copy(repository.repository)
              },
              "issue" => identity,
              "display_number" => issue.display_number
            },
            "revision" => private_copy(issue.revision),
            "content_digest" => private_copy(issue.content_digest)
          }.freeze
        ].freeze
      end

      # Provenance: snapshot_cursor is always null (Dan has no source
      # cursor in dan.snapshot/v1); fetched_unix_seconds is derived from
      # the retained observed_at without reading a clock, and is null
      # when observed_at is absent or not the normalized UTC shape.
      def provenance_for(snapshot)
        raise ArgumentError, "snapshot must be a Domain::Snapshot" unless snapshot.is_a?(Domain::Snapshot)

        {
          "snapshot_cursor" => nil,
          "fetched_unix_seconds" => epoch_seconds(snapshot.observed_at)
        }.freeze
      end

      # The frozen proposal-v1 semantic payload (Taisan
      # workloop_selector::semantic_payload). The optional task members
      # join identity only when non-empty, keeping the recipe (and keys)
      # of proposals minted before those members existed.
      def proposal_payload(selector:, selector_version:, policy_revision:, sources:, task:, required_permissions:)
        task_payload = {
          "intent" => task["intent"],
          "constraints" => task["constraints"],
          "verification_argv" => task["verification_argv"]
        }
        additional = task["additional_verification_argv"]
        if additional.is_a?(Array) && !additional.empty?
          task_payload["additional_verification_argv"] = additional
        end
        writable = task["verification_writable_paths"]
        if writable.is_a?(Array) && !writable.empty?
          task_payload["verification_writable_paths"] = writable
        end
        {
          "schema" => "proposal-v1",
          "selector" => selector,
          "selector_version" => selector_version,
          "policy_revision" => policy_revision,
          "sources" => sources.map { |source| semantic_source(source) },
          "task" => task_payload,
          "required_permissions" => required_permissions
        }
      end

      # The proposal-v1 key the launcher recomputes: SHA-256 over
      # 'proposal-v1:' plus the canonical JSON bytes of the semantic
      # payload. request_id, deadline, rank, timestamps, cursors and
      # display_number are excluded from identity.
      def proposal_key(selector:, selector_version:, policy_revision:, sources:, task:, required_permissions:)
        payload = proposal_payload(
          selector: selector, selector_version: selector_version,
          policy_revision: policy_revision, sources: sources,
          task: task, required_permissions: required_permissions
        )
        Schema::CanonicalJson.digest(PROPOSAL_TAG, payload)
      end

      # Resolves the request's policy_revision against one
      # dan.selector-policy/v1 registry document. Fail-closed: an
      # unsupported version/capability, an invalid request or registry,
      # a selector/selector_version/policy_revision mismatch, an unknown
      # profile or an invalid embedded config yields the matching failure
      # code and no policy.
      def resolve_policy(request:, registry:)
        unless request.is_a?(Hash) && registry.is_a?(Hash)
          raise ArgumentError, "request and registry must be Hashes"
        end

        version = request["protocol_version"]
        return Resolution.new(policy: nil, failure_code: "unsupported_version") if version != PROTOCOL_VERSION

        capabilities = request["capabilities"]
        unless capabilities.is_a?(Array) && capabilities == CAPABILITIES
          return Resolution.new(policy: nil, failure_code: "unsupported_capability")
        end

        return invalid_resolution unless request_valid?(request)
        unless request_within_byte_bounds?(request)
          return Resolution.new(policy: nil, failure_code: "input_limit")
        end
        return invalid_resolution unless request_grammar_valid?(request)

        errors = Schema.check("dan.selector-policy/v1", registry)
        return invalid_resolution unless errors.empty?

        unless registry["selector"] == request["selector"] &&
               registry["selector_version"] == request["selector_version"] &&
               registry["policy_revision"] == request["policy_revision"]
          return invalid_resolution
        end

        config, task_defaults =
          begin
            # Decode private deep copies: Policy::Loader.config deep-freezes
            # its input in place and the caller's registry must stay
            # untouched. Schema-validate first; a non-JSON value in the
            # copy raises Schema::Error and fails closed here.
            Schema.assert_valid!("dan.config/v1", registry["config"])
            [
              Policy::Loader.config(private_copy(registry["config"])),
              private_copy(registry["task_defaults"])
            ]
          rescue Schema::Error
            return invalid_resolution
          end

        profile = registry["profile"]
        if !profile.nil? && !config.selection_profiles.key?(profile)
          return invalid_resolution
        end

        Resolution.new(
          policy: {
            "config" => config,
            "profile" => private_copy(profile),
            "task_defaults" => task_defaults
          }.freeze,
          failure_code: nil
        )
      end

      # Maps one selected issue onto a Taisan proposal candidate. Fails
      # closed: an unresolvable policy revision yields its failure code,
      # an unbound source record (missing revision/content_digest or a
      # retained digest that contradicts title/body) is internal_error,
      # and task fields that cannot fit the wire bounds are member_limit.
      def propose(issue:, request:, registry:, snapshot:)
        raise ArgumentError, "issue must be a Domain::Issue" unless issue.is_a?(Domain::Issue)
        raise ArgumentError, "snapshot must be a Domain::Snapshot" unless snapshot.is_a?(Domain::Snapshot)

        resolution = resolve_policy(request: request, registry: registry)
        return CandidateResult.new(candidate: nil, failure_code: resolution.failure_code, detail: nil) if resolution.failure_code

        unless issue.proposal_bound?
          return CandidateResult.new(candidate: nil, failure_code: "internal_error", detail: "unbound_source")
        end
        if !issue.title.nil? && !issue.body.nil? &&
           issue_content_digest(issue.title, issue.body) != issue.content_digest
          return CandidateResult.new(candidate: nil, failure_code: "internal_error", detail: "content_digest_mismatch")
        end
        if taisan_issue_identity(issue).nil?
          return CandidateResult.new(candidate: nil, failure_code: "internal_error", detail: "unusable_issue_identity")
        end

        defaults = resolution.policy["task_defaults"]["constraints"]
        # Every wire-visible string is a private copy: a caller mutating
        # the request, the domain facts or the registry-derived defaults
        # after the call cannot change the candidate or leave the
        # proposal-v1 key stale.
        constraints = private_copy(constraints_for(request["task_constraints"], defaults)).freeze
        intent = intent_for(issue)
        if constraints.length > MAX_CONSTRAINTS ||
           constraints.any? { |c| c.bytesize > TASK_STRING_MAX_BYTES } ||
           intent.bytesize > INTENT_MAX_BYTES
          return CandidateResult.new(candidate: nil, failure_code: "member_limit", detail: "task_bounds")
        end

        permissions = private_copy(permissions_for(request["required_permissions"])).freeze
        sources = sources_for(issue)
        task_hash = {
          "intent" => intent,
          "constraints" => constraints,
          "verification_argv" => private_copy(request["verification_argv"]).freeze
        }
        additional = request["additional_verification_argv"]
        if additional.is_a?(Array) && !additional.empty?
          task_hash["additional_verification_argv"] = private_copy(additional).freeze
        end
        writable = request["verification_writable_paths"]
        if writable.is_a?(Array) && !writable.empty?
          task_hash["verification_writable_paths"] = private_copy(writable).freeze
        end
        task = task_hash.freeze
        key = proposal_key(
          selector: request["selector"],
          selector_version: request["selector_version"],
          policy_revision: request["policy_revision"],
          sources: sources, task: task, required_permissions: permissions
        )
        candidate = {
          "key" => key,
          "selector" => private_copy(request["selector"]),
          "selector_version" => request["selector_version"],
          "policy_revision" => request["policy_revision"],
          "sources" => sources,
          "task" => task,
          "required_permissions" => permissions,
          "provenance" => provenance_for(snapshot)
        }.freeze
        CandidateResult.new(candidate: candidate, failure_code: nil, detail: nil)
      end

      # Successful response: echoes request_id and protocol fields exactly;
      # candidates keep Dan rank order and never exceed max_candidates.
      def success_response(request:, candidates:)
        unless request.is_a?(Hash) && candidates.is_a?(Array)
          raise ArgumentError, "request must be a Hash and candidates an Array"
        end
        # Fail closed like request_id: a missing, non-integer or
        # out-of-range max_candidates is not a protocol bound, so no
        # bounded success response exists for such a request.
        limit = request["max_candidates"]
        unless limit.is_a?(Integer) && limit >= 1 && limit <= MAX_CANDIDATES
          raise ArgumentError, "max_candidates is not a protocol bound"
        end
        if candidates.length > limit
          raise ArgumentError, "candidates exceed max_candidates"
        end
        unless safe_request_id(request["request_id"])
          raise ArgumentError, "request_id is not a safe bounded wire id"
        end

        response_candidates =
          begin
            private_copy(candidates)
          rescue Schema::Error
            raise ArgumentError, "candidates must be JSON-shaped wire values"
          end

        {
          "protocol_version" => PROTOCOL_VERSION,
          "capabilities" => CAPABILITIES,
          "request_id" => private_copy(request["request_id"]),
          "status" => "ok",
          "candidates" => response_candidates
        }.freeze
      end

      # Failure response: bounded fixed redacted message per code; the
      # request_id is echoed only when it is a safe bounded wire id and is
      # null otherwise. A caller-supplied message is used only when it
      # fits the wire bounds; otherwise the fixed message is used.
      def failure_response(request_id: nil, code:, message: nil)
        unless FAILURE_CODES.include?(code)
          raise ArgumentError, "unknown failure code"
        end

        {
          "protocol_version" => PROTOCOL_VERSION,
          "request_id" => private_copy(safe_request_id(request_id)),
          "status" => "error",
          "error" => {
            "code" => private_copy(code),
            "message" => private_copy(safe_message(code, message))
          }.freeze
        }.freeze
      end

      # Request schema errors against the request member of the pinned
      # Taisan selector protocol schema. The document root is a oneOf of
      # request | success | failure; validating the request member
      # specifically keeps a structurally valid success or failure
      # message from passing as a request.
      def request_errors(request)
        Schema.check_ref("taisan.selector-protocol/v1#/$defs/request", request)
      end

      def request_valid?(request)
        request_errors(request).empty?
      end

      # Cross-field and grammar rules the structural schema cannot express:
      # non-empty additional_verification_argv requires a non-empty primary
      # verification_argv, and verification_writable_paths must be
      # normalized relative in-tree paths with no duplicates or
      # ancestor/descendant nesting (Taisan validate_verification_writable_paths).
      def request_grammar_valid?(request)
        return false unless request.is_a?(Hash)

        additional = request["additional_verification_argv"]
        if additional.is_a?(Array) && !additional.empty?
          primary = request["verification_argv"]
          return false unless primary.is_a?(Array) && !primary.empty?
        end

        writable = request["verification_writable_paths"]
        return false if writable.is_a?(Array) && !writable_paths_valid?(writable)

        true
      end

      def writable_paths_valid?(paths)
        seen = []
        paths.each do |value|
          return false unless value.is_a?(String)

          path = value.dup.force_encoding(Encoding::UTF_8)
          return false unless path.valid_encoding?
          return false if writable_path_invalid?(path)
          seen.each do |existing|
            return false if existing == path
            return false if path.start_with?(existing + "/") ||
                            existing.start_with?(path + "/")
          end
          seen << path
        end
        true
      end

      def writable_path_invalid?(value)
        return true if value.empty?
        return true if value.start_with?("/") || value.end_with?("/")

        value.split("/", -1).any? do |component|
          component.empty? || component == "." || component == ".." || component == ".git"
        end
      end

      # Normative UTF-8 byte bounds (Taisan docs/selector-protocol.md):
      # the schema's maxLength constrains characters and the receiver must
      # additionally enforce the byte limits. Runs only after schema
      # validation, so every field is already the declared type.
      def request_within_byte_bounds?(request)
        raise ArgumentError, "request must be a Hash" unless request.is_a?(Hash)

        return false if safe_request_id(request["request_id"]).nil?

        ids =
          request["repositories"].flat_map { |repo| [repo["host"], repo["repository"]] } +
          request["excluded_sources"].flat_map do |excluded|
            [excluded["repository"]["host"], excluded["repository"]["repository"], excluded["issue"]]
          end
        return false unless ids.all? { |id| id.bytesize <= REQUEST_ID_MAX_BYTES }

        return false unless request["task_constraints"].all? { |c| c.bytesize <= TASK_STRING_MAX_BYTES }
        argv = request["verification_argv"]
        return false unless argv.all? { |arg| arg.bytesize <= TASK_STRING_MAX_BYTES }
        return false if argv.sum(&:bytesize) > ARGV_TOTAL_MAX_BYTES

        additional = request["additional_verification_argv"]
        if additional.is_a?(Array)
          additional.each do |command|
            return false unless command.all? { |arg| arg.bytesize <= TASK_STRING_MAX_BYTES }
            return false if command.sum(&:bytesize) > ARGV_TOTAL_MAX_BYTES
          end
        end

        writable = request["verification_writable_paths"]
        if writable.is_a?(Array)
          return false unless writable.all? { |path| path.bytesize <= WRITABLE_PATH_MAX_BYTES }
        end

        request["required_permissions"].all? { |perm| perm.bytesize <= PERMISSION_MAX_BYTES }
      end

      def invalid_resolution
        Resolution.new(policy: nil, failure_code: "invalid_request")
      end

      # Deep copy of a schema-validated JSON subtree — every container and
      # string is a fresh object, so freezing the copy never touches the
      # caller's data. String copies are force-encoded UTF-8 (the wire and
      # JSON encoding): bytes are unchanged but a non-UTF-8 tag cannot
      # leak onto the wire, where JSON serialization would raise. JSON
      # scalars are already immutable and pass through. Anything that is
      # not JSON-shaped (a non-string object key, a symbol, an arbitrary
      # object) raises Schema::Error instead of passing the caller's
      # object through by identity, so the copy can never leak a freeze or
      # a mutation back into caller state.
      def private_copy(node)
        case node
        when Hash
          node.each_with_object({}) do |(key, value), copy|
            unless key.is_a?(String)
              raise Schema::Error.new(
                Schema::Violation.new(path: ["$"], code: "object key is not a string", detail: nil)
              )
            end

            copy[key.dup.force_encoding(Encoding::UTF_8)] = private_copy(value)
          end
        when Array
          node.map { |value| private_copy(value) }
        when String
          node.dup.force_encoding(Encoding::UTF_8)
        when nil, true, false, Integer, Float
          node
        else
          raise Schema::Error.new(
            Schema::Violation.new(path: ["$"], code: "value is not JSON-shaped", detail: nil)
          )
        end
      end

      def semantic_source(source)
        unless source.is_a?(Hash) && source["issue"].is_a?(Hash)
          raise ArgumentError, "source must be a wire source hash"
        end

        issue = source["issue"]
        repository = issue["repository"]
        unless repository.is_a?(Hash)
          raise ArgumentError, "source issue must carry a repository hash"
        end

        {
          "host" => repository["host"],
          "repository" => repository["repository"],
          "issue" => issue["issue"],
          "revision" => source["revision"],
          "content_digest" => source["content_digest"]
        }
      end

      # Folds every run of Unicode control characters into one space so a
      # snapshot title can never carry a control character onto the wire.
      def fold_control_characters(text)
        out = +""
        pending_space = false
        text.each_char do |char|
          ord = char.ord
          if ord < 0x20 || (ord >= 0x7f && ord <= 0x9f)
            pending_space = !out.empty?
          else
            if pending_space
              out << " "
              pending_space = false
            end
            out << char
          end
        end
        out
      end

      def fallback_intent(issue)
        if issue.display_number.is_a?(Integer) && issue.display_number >= 1
          "Address issue #" + decimal_digits(issue.display_number)
        else
          repository = issue.identity.repository
          "Address issue " + repository.host + "/" + repository.repository + "/" + issue.identity.issue
        end
      end

      def decimal_digits(value)
        out = +""
        value.abs.digits.reverse_each { |digit| out << (48 + digit).chr }
        out
      end

      # Pure civil-date to Unix seconds conversion (Howard Hinnant's
      # days_from_civil); fractional seconds are truncated. No clock read.
      # Impossible calendar dates (e.g. February 30, non-leap February
      # 29) and pre-1970 instants (negative seconds, which the pinned
      # Taisan schema rejects because fetched_unix_seconds has minimum 0)
      # are unparseable and yield nil, never a fabricated value.
      def epoch_seconds(value)
        return nil unless value.is_a?(String)

        matched = TIMESTAMP.match(value)
        return nil if matched.nil?

        year = matched[1].to_i
        month = matched[2].to_i
        day = matched[3].to_i
        hour = matched[4].to_i
        minute = matched[5].to_i
        second = matched[6].to_i
        return nil if hour > 23 || minute > 59 || second > 59
        return nil if month < 1 || month > 12
        return nil if day < 1 || day > days_in_month(year, month)

        seconds = days_from_civil(year, month, day) * 86_400 + hour * 3600 + minute * 60 + second
        return nil if seconds.negative?

        seconds
      end

      def days_in_month(year, month)
        case month
        when 1, 3, 5, 7, 8, 10, 12 then 31
        when 4, 6, 9, 11 then 30
        else
          leap = (year % 4).zero? && (!(year % 100).zero? || (year % 400).zero?)
          leap ? 29 : 28
        end
      end

      def days_from_civil(year, month, day)
        adjusted_year = month <= 2 ? year - 1 : year
        era = (adjusted_year >= 0 ? adjusted_year : adjusted_year - 399) / 400
        year_of_era = adjusted_year - era * 400
        month_term = month > 2 ? month - 3 : month + 9
        day_of_year = (153 * month_term + 2) / 5 + day - 1
        day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year
        era * 146_097 + day_of_era - 719_468
      end

      def string_list!(value, name)
        unless value.is_a?(Array) && value.all? { |entry| entry.is_a?(String) }
          raise ArgumentError, name + " must be an Array of Strings"
        end
      end

      # A safe bounded wire id: a String whose bytes are valid UTF-8,
      # 1..512 bytes, with no Unicode control characters. Bytes are
      # interpreted as UTF-8 (the wire encoding) — a string that is not
      # valid UTF-8 is never safe, and the encoding check runs before
      # match? so invalid bytes fail closed instead of raising.
      def safe_request_id(request_id)
        return nil unless request_id.is_a?(String)

        utf8 = request_id.dup.force_encoding(Encoding::UTF_8)
        return nil unless utf8.valid_encoding?
        return nil if utf8.bytesize < 1 || utf8.bytesize > REQUEST_ID_MAX_BYTES
        return nil if CONTROL_CHARS.match?(utf8)

        utf8
      end

      def safe_message(code, message)
        if message.is_a?(String)
          utf8 = message.dup.force_encoding(Encoding::UTF_8)
          if utf8.valid_encoding? &&
             utf8.bytesize >= 1 && utf8.bytesize <= FAILURE_MESSAGE_MAX_BYTES &&
             !CONTROL_CHARS.match?(utf8)
            return utf8
          end
        end
        FAILURE_MESSAGES.fetch(code)
      end
    end
  end
end
