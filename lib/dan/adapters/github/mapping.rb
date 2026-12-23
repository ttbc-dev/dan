# frozen_string_literal: true

require_relative "../../domain/identity"
require_relative "../../domain/issue"
require_relative "../../dependency/extract"

module Dan
  module Adapters
    module GitHub
      # Pure GitHub observation mapping (docs/github-observation-v1.md):
      # turns recorded GitHub REST/GraphQL payloads into dan.snapshot/v1
      # observedIssue facts, in-flight pull-request associations, native
      # dependency references and read coverage marks. No network, process,
      # environment, clock or filesystem access (the only file reads are
      # the stdlib digest and date lazy requires, matching
      # Schema::CanonicalJson): the HTTP client, credential handling and
      # pagination loop belong to the GitHubSourceAdapter (issue #14).
      #
      # Every mapping step is fail-closed: a payload that cannot be
      # represented faithfully returns a failure code (never a fabricated
      # fact, never an empty list standing in for a failed read). A nil
      # fact means "not observed" and is distinct from false or [].
      module Mapping
        HOST = "github.com"
        API_VERSION = "2022-11-28"

        # InFlightFact.kind for pull-request associations.
        KIND_PULL_REQUEST = "pull_request"

        # Read-failure vocabulary shared with the CLI/Taisan taxonomy.
        FAILURE_AUTHENTICATION = "authentication_failed"
        FAILURE_SOURCE = "source_unavailable"
        FAILURE_INVALID = "invalid_request"

        # GitHub completion-reason vocabulary: REST state_reason enum and
        # GraphQL IssueStateReason (verified 2026-12-21).
        STATE_REASONS = %w[completed reopened not_planned duplicate].freeze

        # dan.snapshot/v1 representation bounds.
        TITLE_MAX_CHARS = 1024
        BODY_MAX_CHARS = 262_144
        LABEL_MAX_CHARS = 256
        LABELS_MAX = 64
        ID_MAX_BYTES = 512
        NUMBER_MAX = 18_446_744_073_709_551_615
        IN_FLIGHT_MAX = 32

        # Coverage marks (dan.snapshot/v1 coverage enum).
        COVERAGE_COMPLETE = :complete
        COVERAGE_INCOMPLETE = :incomplete
        COVERAGE_UNKNOWN = :unknown

        # Canonical content digest tag (frozen Taisan s1-issue-v1 derivation,
        # issue #17; the adapter binds title and body to the same digest).
        DIGEST_TAG = "s1-issue-v1:"

        # boundedText / bodyText forbid C0 controls except tab, LF, CR and
        # forbid DEL/C1; the snapshot id and label grammars forbid every
        # control character.
        TEXT_CONTROL = /[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f-\u009f]/.freeze
        ID_CONTROL = /[\u0000-\u001f\u007f-\u009f]/.freeze
        DATE_TIME = /\A([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.[0-9]{1,9})?Z\z/.freeze
        REPOSITORY_URL = %r{\Ahttps://api\.github\.com/repos/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)\z}.freeze
        private_constant :TEXT_CONTROL, :ID_CONTROL, :DATE_TIME, :REPOSITORY_URL

        # One mapping result: a value, or a failure code with a bounded
        # machine-readable detail. Never both.
        Result = Data.define(:value, :failure_code, :detail) do
          def ok?
            failure_code.nil?
          end
        end

        EMPTY_LIST = [].freeze
        private_constant :EMPTY_LIST

        module_function

        # Classifies a failed read into the frozen failure vocabulary.
        # 401 is an authentication failure; 422 is an invalid request
        # (programming error); 403/429 rate limits, 404/410 missing or
        # deleted resources, 301 renamed repositories, 5xx and transport
        # failures are source_unavailable. A failure is never an empty
        # observation.
        def read_failure(status)
          return FAILURE_AUTHENTICATION if status == 401
          return FAILURE_INVALID if status == 422

          FAILURE_SOURCE
        end

        # Maps one REST /repos/{owner}/{repo}/issues/{number} payload into
        # a dan.snapshot/v1 observedIssue wire hash. `repository` is the
        # authorized RepositoryRef whose opaque repository id the adapter
        # resolved from the request scope; `in_flight` is the association
        # facts from in_flight_facts (nil when not observed).
        #
        # A payload carrying `pull_request` is a pull request in the shared
        # issue/PR number namespace and is rejected as not-an-issue.
        def issue_facts(payload, repository:, in_flight: nil)
          return failure(FAILURE_SOURCE, "payload_not_object") unless payload.is_a?(Hash)
          return failure(FAILURE_INVALID, "not_an_issue") if payload.key?("pull_request")
          repo_id = repository.is_a?(Domain::RepositoryRef) ? utf8_id(repository.repository) : nil
          # The host comparison is byte equality, so a binary-tagged
          # ASCII-only host ("github.com".b) passes — fine as long as the
          # emitted fact carries the canonical UTF-8 literal, not the
          # caller's tagged string.
          unless repository.is_a?(Domain::RepositoryRef) && repository.host == HOST && repo_id
            return failure(FAILURE_INVALID, "repository_outside_scope")
          end

          node_id = utf8_id(payload["node_id"])
          number = payload["number"]
          return failure(FAILURE_SOURCE, "missing_identity") unless node_id

          # A PR node id (`PR_...`) is a pull request even when the
          # `pull_request` marker key is absent — rejected as not-an-issue
          # before the remaining identity fields are checked, so a
          # PR-shaped payload can never be emitted as an issue fact.
          return failure(FAILURE_INVALID, "not_an_issue") if node_id.start_with?("PR_")

          unless number.is_a?(Integer) && number >= 1 && number <= NUMBER_MAX
            return failure(FAILURE_SOURCE, "missing_identity")
          end

          # Caller-supplied in_flight must already be an inFlight-shaped
          # fact list deduplicated by ref — the shape in_flight_facts
          # produces (nil when unobserved). A malformed or unnormalized
          # argument is a caller-contract violation, not wire evidence,
          # and fails closed before it can reach a successful snapshot
          # verbatim (duplicate refs would smuggle unmerged states past
          # merge_fact's conflict rule).
          unless in_flight.nil?
            return failure(FAILURE_INVALID, "in_flight_invalid") unless in_flight.is_a?(Array)
            return failure(FAILURE_INVALID, "in_flight_above_bound") if in_flight.size > IN_FLIGHT_MAX

            # Normalize before deduplicating and emitting: keying the raw
            # strings would let two refs equal modulo encoding tag slip
            # past the duplicate check (String#eql? is tag-sensitive),
            # and emitting the originals would let a foreign-tagged id
            # cross the boundary unnormalized.
            refs = {}
            normalized = []
            in_flight.each do |fact|
              shaped = fact.is_a?(Hash) && fact.size == 3 &&
                       fact.key?("kind") && fact.key?("ref") && fact.key?("state")
              kind = shaped && utf8_id(fact["kind"])
              ref = shaped && utf8_id(fact["ref"])
              raw_state = shaped ? fact["state"] : nil
              state = raw_state.nil? ? nil : utf8_id(raw_state)
              return failure(FAILURE_INVALID, "in_flight_invalid") unless
                kind && ref && (raw_state.nil? || state)
              return failure(FAILURE_INVALID, "in_flight_invalid") if refs[ref]

              refs[ref] = true
              normalized << { "kind" => kind, "ref" => ref, "state" => state }
            end
            in_flight = normalized
          end

          title = payload.key?("title") ? payload["title"] : nil
          if title.is_a?(String)
            title = utf8_view(title)
            return failure(FAILURE_SOURCE, "title_unrepresentable") if title.nil?
          end
          unless title.nil? || (title.is_a?(String) && title.length <= TITLE_MAX_CHARS && !TEXT_CONTROL.match?(title))
            return failure(FAILURE_SOURCE, "title_unrepresentable")
          end

          body = map_body(payload)
          return body if body.is_a?(Result)

          labels = map_labels(payload)
          return labels if labels.is_a?(Result)

          milestone = map_milestone(payload)
          return milestone if milestone.is_a?(Result)

          state = map_state(payload)
          return state if state.is_a?(Result)

          state_reason = map_state_reason(payload)
          return state_reason if state_reason.is_a?(Result)

          created_at = map_timestamp(payload, "created_at")
          return created_at if created_at.is_a?(Result)

          updated_at = map_timestamp(payload, "updated_at")
          return updated_at if updated_at.is_a?(Result)

          digest = content_digest(title, body)

          success(
            "repository" => { "host" => HOST, "repository" => repo_id },
            "issue" => node_id,
            "display_number" => number,
            "revision" => updated_at,
            "content_digest" => digest,
            "title" => title,
            "body" => body,
            "labels" => labels,
            "milestone" => milestone,
            "state" => state,
            "state_reason" => state_reason,
            "created_at" => created_at,
            "updated_at" => updated_at,
            "in_flight" => in_flight
          )
        end

        # Canonical issue-content digest: SHA-256 over "s1-issue-v1:" plus
        # title, a line feed and body. nil when either half is unobserved.
        def content_digest(title, body)
          return nil unless title.is_a?(String) && body.is_a?(String)

          # Lazy stdlib require: require 'dan' must not load external
          # features (enforced by test/test_bootstrap.rb).
          require "digest"
          Digest::SHA256.hexdigest(DIGEST_TAG + title + "\n" + body)
        end

        # Maps a pull-request state into the InFlightFact state vocabulary
        # ("open", "draft", "closed", "merged") or nil when the state cannot
        # be observed. Accepts GraphQL (OPEN/CLOSED/MERGED, isDraft, merged)
        # and REST (open/closed, draft, merged/merged_at) shapes.
        def pull_request_state(state, draft: false, merged: false)
          return "merged" if merged == true
          utf8 = utf8_view(state)
          return nil if utf8.nil?

          case utf8
          when "OPEN", "open" then draft == true ? "draft" : "open"
          when "CLOSED", "closed" then "closed"
          when "MERGED", "merged" then "merged"
          end
        end

        # Observed association pair: the in_flight facts plus the coverage
        # mark of the reads that produced them. Each surface is nil (not
        # attempted) or an Array of nodes (attempted, possibly empty); its
        # coverage comes from read_coverage. The pair is the primary API so
        # an unread or failed surface can never be paired with facts that
        # look completely observed: availability turns a non-complete
        # coverage into UNKNOWN. A nil surface paired with a complete mark
        # is a caller-contract violation and fails closed; nil + incomplete
        # (failed read) or nil + unknown (unattempted) stay honest marks.
        def association_observation(closing:, cross:, closing_coverage:, timeline_coverage:)
          if (closing.nil? && closing_coverage == COVERAGE_COMPLETE) ||
             (cross.nil? && timeline_coverage == COVERAGE_COMPLETE)
            return failure(FAILURE_INVALID, "inconsistent_coverage")
          end

          coverage = association_coverage(closing: closing_coverage, timeline: timeline_coverage)
          facts = in_flight_facts(closing: closing, cross: cross)
          return facts unless facts.ok?

          success("in_flight" => facts.value, "coverage" => coverage)
        end

        # Builds the in_flight facts for one issue from the two association
        # surfaces: `closing` (GraphQL closedByPullRequestsReferences nodes)
        # and `cross` (GraphQL timeline cross-referenced event nodes or REST
        # timeline cross-referenced events). nil means the surface was not
        # observed; an array (possibly empty) is an observed surface. Only
        # pull-request sources become facts; cross-referenced issues are not
        # work associations.
        #
        # Facts are deduplicated by PR node_id ref. When two observations of
        # the same PR disagree, a known state beats nil and two conflicting
        # known states become nil (UNKNOWN downstream). Ordering is
        # deterministic by (ref, state).
        def in_flight_facts(closing: nil, cross: nil)
          return success(nil) if closing.nil? && cross.nil?

          facts = {}
          conflicted = {}
          closing = EMPTY_LIST if closing.nil?
          cross = EMPTY_LIST if cross.nil?
          return failure(FAILURE_SOURCE, "malformed_association") unless closing.is_a?(Array) && cross.is_a?(Array)

          closing.each do |node|
            return failure(FAILURE_SOURCE, "malformed_association") unless node.is_a?(Hash)

            mapped = association_entry(node)
            return mapped if mapped.is_a?(Result)

            merge_fact(facts, conflicted, mapped)
          end
          cross.each do |event|
            return failure(FAILURE_SOURCE, "malformed_association") unless event.is_a?(Hash)

            node = cross_referenced_pull_request(event)
            return node if node.is_a?(Result)
            next if node.nil?

            mapped = association_entry(node)
            return mapped if mapped.is_a?(Result)

            merge_fact(facts, conflicted, mapped)
          end

          return failure(FAILURE_SOURCE, "in_flight_above_bound") if facts.size > IN_FLIGHT_MAX

          success(facts.values.sort_by { |fact| [fact["ref"], fact["state"].nil? ? "" : fact["state"]] })
        end

        # Completeness of one paginated read: complete only when the read
        # was attempted, every page succeeded and the final page reported
        # no next page (no Link rel="next" / hasNextPage false). A failed
        # or truncated read is incomplete; an un-attempted read is unknown.
        def read_coverage(fetched:, complete:, failed:)
          return COVERAGE_UNKNOWN unless fetched == true
          return COVERAGE_INCOMPLETE if failed == true || complete != true

          COVERAGE_COMPLETE
        end

        # Combines the coverage of the two association surfaces into the
        # snapshot's coverage.in_flight mark. Complete requires both
        # surfaces complete; an un-attempted surface keeps it unknown.
        def association_coverage(closing:, timeline:)
          if closing == COVERAGE_UNKNOWN || timeline == COVERAGE_UNKNOWN
            return COVERAGE_UNKNOWN
          end
          return COVERAGE_COMPLETE if closing == COVERAGE_COMPLETE && timeline == COVERAGE_COMPLETE

          COVERAGE_INCOMPLETE
        end

        # Maps the items of a REST dependencies/blocked_by read into
        # Extract::NativeRef values for one observed source issue.
        # `scope_by_full_name` maps authorized "owner/repo" names to the
        # opaque repository ids used in the snapshot scope. A target outside
        # the authorized scope keeps its full name as designator so
        # extraction retains an unresolved edge with the raw token: the
        # foreign repository is never fetched or resolved.
        def native_refs(blocked_by:, source:, scope_by_full_name:)
          return failure(FAILURE_SOURCE, "payload_not_array") unless blocked_by.is_a?(Array)
          # The source must be a well-formed GitHub issue identity — the
          # same fail-closed boundary issue_facts applies to its
          # repository argument — so a foreign-host or malformed source is
          # never silently emitted as a GitHub-native dependency edge.
          source_repo = source.is_a?(Domain::IssueIdentity) &&
                        source.repository.is_a?(Domain::RepositoryRef) &&
                        source.repository.host == HOST &&
                        utf8_id(source.repository.repository)
          source_issue = source.is_a?(Domain::IssueIdentity) && utf8_id(source.issue)
          unless source_repo && source_issue
            return failure(FAILURE_INVALID, "malformed_source")
          end
          return failure(FAILURE_INVALID, "malformed_scope") unless scope_by_full_name.is_a?(Hash)

          # The emitted identity carries normalized UTF-8 copies, not the
          # caller's original strings — the same boundary issue_facts
          # applies. The authorized scope is keyed by canonical
          # owner/name and folded the same way native_blocking_refs does
          # (repository names are case-insensitive; both sides ASCII
          # before folding so Unicode lookalikes cannot claim an
          # authorized identity).
          normalized_source = Domain::IssueIdentity.new(
            repository: Domain::RepositoryRef.new(host: HOST, repository: source_repo),
            issue: source_issue
          )
          scope = {}
          scope_by_full_name.each do |name, repo_id|
            view = utf8_view(name)
            rid = utf8_id(repo_id)
            return failure(FAILURE_INVALID, "malformed_scope") unless view && view.ascii_only? && rid
            # Two authorized names equal modulo ASCII case would resolve
            # the same item to different ids — ambiguous scope, not a
            # resolvable map.
            return failure(FAILURE_INVALID, "malformed_scope") if scope.key?(view.downcase)

            scope[view.downcase] = rid
          end

          refs = blocked_by.map do |item|
            return failure(FAILURE_SOURCE, "malformed_dependency") unless item.is_a?(Hash)

            number = item["number"]
            full_name = repository_full_name(item["repository_url"])
            node_id = utf8_id(item["node_id"])
            unless node_id && !node_id.start_with?("PR_") &&
                   number.is_a?(Integer) && number >= 1 &&
                   number <= NUMBER_MAX && full_name
              return failure(FAILURE_SOURCE, "malformed_dependency")
            end

            repo_id = full_name.ascii_only? ? scope[full_name.downcase] : nil
            Dependency::Extract::NativeRef.new(
              source: normalized_source,
              host: HOST,
              repository: repo_id || full_name,
              number: number,
              raw: full_name + "#" + decimal(number)
            )
          end
          success(refs)
        end

        # Maps the items of a REST dependencies/blocking read for one
        # observed target issue X into reverse NativeRef values: each item
        # names an issue Y that is blocked by X, so the dependency edge is
        # Y -> X. `target` is X's identity, `target_number` its display
        # number, `target_full_name` the authorized full name of X's
        # repository and `scope_by_full_name` the authorized
        # "owner/repo" -> opaque repository id map.
        #
        # Items naming a repository outside the authorized scope are
        # skipped (the foreign repository is never fetched or assigned an
        # opaque identity). In-scope items yield a NativeRef whose source
        # is the dependent issue identity; that source may be unobserved,
        # in which case extraction retains source_not_observed evidence.
        def native_blocking_refs(blocking:, target:, target_number:, target_full_name:, scope_by_full_name:)
          return failure(FAILURE_SOURCE, "payload_not_array") unless blocking.is_a?(Array)
          return failure(FAILURE_INVALID, "malformed_scope") unless scope_by_full_name.is_a?(Hash)

          # GitHub repository names are case-insensitive; the authorized
          # scope map is keyed by canonical owner/name. Normalizing the
          # lookup keeps an in-scope item with a case-variant
          # repository_url from being silently dropped as out-of-scope.
          # Both sides must be ASCII before folding — the same rule
          # resolve_repositories applies — because unrestricted downcase
          # folds Unicode lookalikes (Kelvin sign U+212A -> 'k') onto the
          # authorized ASCII key and would let a fold lookalike claim an
          # authorized identity.
          scope = {}
          scope_by_full_name.each do |full_name, repo_id|
            view = utf8_view(full_name)
            rid = utf8_id(repo_id)
            return failure(FAILURE_INVALID, "malformed_scope") unless view && view.ascii_only? && rid
            return failure(FAILURE_INVALID, "malformed_scope") if scope.key?(view.downcase)

            scope[view.downcase] = rid
          end
          target_view = utf8_view(target_full_name)
          target_key = target_view && target_view.ascii_only? && target_view.downcase
          target_repo = target.is_a?(Domain::IssueIdentity) &&
                        target.repository.is_a?(Domain::RepositoryRef) &&
                        utf8_id(target.repository.repository)
          target_issue = target.is_a?(Domain::IssueIdentity) && utf8_id(target.issue)
          unless target_repo && target_issue &&
                 target.repository.host == HOST &&
                 target_number.is_a?(Integer) && target_number >= 1 &&
                 target_number <= NUMBER_MAX &&
                 target_key && scope[target_key] == target_repo
            return failure(FAILURE_INVALID, "malformed_target")
          end

          raw = target_view + "#" + decimal(target_number)
          refs = []
          sources = []
          blocking.each do |item|
            return failure(FAILURE_SOURCE, "malformed_dependency") unless item.is_a?(Hash)

            number = item["number"]
            full_name = repository_full_name(item["repository_url"])
            node_id = utf8_id(item["node_id"])
            unless node_id && !node_id.start_with?("PR_") &&
                   number.is_a?(Integer) && number >= 1 && number <= NUMBER_MAX &&
                   full_name
              return failure(FAILURE_SOURCE, "malformed_dependency")
            end
            repo_id = scope[full_name.downcase]
            next if repo_id.nil?

            source = Domain::IssueIdentity.new(
              repository: Domain::RepositoryRef.new(host: HOST, repository: repo_id),
              issue: node_id
            )
            refs << Dependency::Extract::NativeRef.new(
              source: source,
              host: HOST,
              repository: target_repo,
              number: target_number,
              raw: raw
            )
            sources << { "repository" => repo_id, "issue" => node_id, "number" => number }
          end
          success({ "refs" => refs, "sources" => sources })
        end

        def success(value)
          Result.new(value: value, failure_code: nil, detail: nil)
        end

        def failure(code, detail = nil)
          Result.new(value: nil, failure_code: code, detail: detail)
        end

        def valid_id?(value)
          !utf8_id(value).nil?
        end

        # Views a wire or caller string as UTF-8: the UTF-8-tagged view
        # when the bytes are valid UTF-8, nil otherwise. Grammar checks
        # run on this view so a binary-tagged or non-ASCII-compatible
        # tagged string fails closed instead of raising
        # Encoding::CompatibilityError (or an invalid-byte ArgumentError)
        # on a UTF-8 regexp, split, fold or prefix operation.
        def utf8_view(value)
          return nil unless value.is_a?(String)

          utf8 = value.dup.force_encoding(Encoding::UTF_8)
          utf8.valid_encoding? ? utf8 : nil
        end

        # The id grammar's normalized form: the UTF-8 view of a valid id,
        # or nil. Callers that emit the id downstream keep the returned
        # view so only UTF-8-tagged ids leave the boundary.
        def utf8_id(value)
          utf8 = utf8_view(value)
          return nil if utf8.nil? || utf8.empty? || utf8.bytesize > ID_MAX_BYTES ||
                        ID_CONTROL.match?(utf8)

          utf8
        end

        # Extracts "owner/repo" from a REST repository_url, or nil.
        def repository_full_name(url)
          utf8 = utf8_view(url)
          return nil unless utf8

          matched = REPOSITORY_URL.match(utf8)
          matched && matched[1]
        end

        def map_body(payload)
          return nil unless payload.key?("body")

          body = payload["body"]
          # GitHub returns body null for an observed empty body; the key
          # being absent is an unobserved fact and stays nil.
          return "" if body.nil?
          body = utf8_view(body)
          unless body && body.length <= BODY_MAX_CHARS && !TEXT_CONTROL.match?(body)
            return failure(FAILURE_SOURCE, "body_unrepresentable")
          end

          body
        end

        def map_labels(payload)
          return nil unless payload.key?("labels")

          labels = payload["labels"]
          return nil if labels.nil?
          return failure(FAILURE_SOURCE, "labels_unrepresentable") unless labels.is_a?(Array)
          return failure(FAILURE_SOURCE, "labels_unrepresentable") if labels.length > LABELS_MAX

          labels.map do |entry|
            name = entry.is_a?(Hash) ? utf8_view(entry["name"]) : nil
            unless name && !name.empty? && name.length <= LABEL_MAX_CHARS && !ID_CONTROL.match?(name)
              return failure(FAILURE_SOURCE, "labels_unrepresentable")
            end

            name
          end
        end

        def map_milestone(payload)
          return nil unless payload.key?("milestone")

          milestone = payload["milestone"]
          return nil if milestone.nil?
          return failure(FAILURE_SOURCE, "milestone_unrepresentable") unless milestone.is_a?(Hash)

          title = utf8_id(milestone["title"])
          return failure(FAILURE_SOURCE, "milestone_unrepresentable") unless title

          title
        end

        def map_state(payload)
          return nil unless payload.key?("state")

          state = payload["state"]
          return nil if state.nil?

          utf8 = utf8_view(state)
          case utf8
          when "open", "closed" then return utf8
          end

          failure(FAILURE_SOURCE, "unknown_state")
        end

        def map_state_reason(payload)
          return nil unless payload.key?("state_reason")

          reason = payload["state_reason"]
          # The completion reason is retained verbatim: unknown values stay
          # unknown downstream and are never reinterpreted here.
          return nil if reason.nil?
          utf8 = utf8_id(reason)
          return utf8 if utf8

          failure(FAILURE_SOURCE, "malformed_state_reason")
        end

        def map_timestamp(payload, key)
          return nil unless payload.key?(key)

          value = payload[key]
          return nil if value.nil?
          utf8 = utf8_view(value)
          return utf8 if utf8 && valid_date_time?(utf8)

          failure(FAILURE_SOURCE, "malformed_timestamp")
        end

        # Strict normalized-UTC RFC3339, the same acceptance the snapshot
        # schema validator applies (Schema::Validator#date_time?): shape
        # plus real calendar validity. Time.iso8601 rolls invalid dates
        # over instead of raising, so the calendar fields are verified
        # explicitly.
        def valid_date_time?(value)
          match = DATE_TIME.match(value)
          return false unless match

          year, month, day, hour, min, sec = match[1, 6].map { |part| part.to_i }
          return false if hour > 23 || min > 59 || sec > 59

          require "date"
          # RFC3339 is proleptic Gregorian; Date's default calendar start
          # would let pre-1582 Julian leap days (e.g. 1500-02-29) pass.
          Date.valid_date?(year, month, day, Date::GREGORIAN)
        end

        # Extracts the pull-request node from a cross-referenced event:
        # GraphQL carries source { __typename: "PullRequest", ... }; REST
        # timeline events carry source.issue with a non-null pull_request
        # object for PRs. Cross-referenced issues return nil. A malformed
        # source (absent, not an object, or matching neither wire shape)
        # fails closed instead of silently dropping the event.
        def cross_referenced_pull_request(event)
          source = event["source"]
          return failure(FAILURE_SOURCE, "malformed_association") unless source.is_a?(Hash)

          # A source carrying __typename is the GraphQL ReferencedSubject
          # shape: PullRequest and Issue are the only union members.
          typename = source["__typename"]
          if typename
            return source if typename == "PullRequest"
            return nil if typename == "Issue"

            return failure(FAILURE_SOURCE, "malformed_association")
          end

          if source.key?("issue")
            issue = source["issue"]
            return failure(FAILURE_SOURCE, "malformed_association") unless issue.is_a?(Hash)
            pull = issue["pull_request"]
            return failure(FAILURE_SOURCE, "malformed_association") unless pull.nil? || pull.is_a?(Hash)

            return pull ? issue : nil
          end

          failure(FAILURE_SOURCE, "malformed_association")
        end

        # Maps one PR node (GraphQL: id/state/isDraft/merged; REST: node_id/
        # state/draft/pull_request.merged_at) into an InFlightFact hash.
        def association_entry(node)
          ref = utf8_id(node["id"]) || utf8_id(node["node_id"])
          return failure(FAILURE_SOURCE, "malformed_association") unless ref

          pull = node["pull_request"]
          merged = node["merged"] == true || (pull.is_a?(Hash) && !pull["merged_at"].nil?)
          draft = node["isDraft"] == true || node["draft"] == true
          {
            "kind" => KIND_PULL_REQUEST,
            "ref" => ref,
            "state" => pull_request_state(node["state"], draft: draft, merged: merged)
          }
        end

        # A conflict between two known states records nil and is sticky:
        # `conflicted` marks refs whose state is nil because observations
        # disagreed, so a later observation cannot erase the conflict and
        # turn contested work into a known inactive fact.
        def merge_fact(facts, conflicted, fact)
          ref = fact["ref"]
          existing = facts[ref]
          if existing.nil?
            facts[ref] = fact
            return
          end

          return if conflicted[ref]

          existing_state = existing["state"]
          new_state = fact["state"]
          if existing_state.nil?
            facts[ref] = fact
          elsif new_state.nil? || new_state == existing_state
            # keep the known state
          else
            facts[ref] = { "kind" => existing["kind"], "ref" => ref, "state" => nil }
            conflicted[ref] = true
          end
        end

        # Decimal rendering without to_s/interpolation (Core purity gate).
        def decimal(value)
          digits = value.abs.digits
          out = value.negative? ? (+"-") : +""
          digits.reverse_each { |digit| out << (48 + digit).chr }
          out
        end

        private_class_method :map_body, :map_labels, :map_milestone, :map_state,
                             :map_state_reason, :map_timestamp, :valid_date_time?,
                             :association_entry, :cross_referenced_pull_request,
                             :merge_fact, :decimal
      end
    end
  end
end
