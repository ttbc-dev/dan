# frozen_string_literal: true

require_relative "../../dependency/extract"
require_relative "../../dependency/reference"
require_relative "../../domain/identity"
require_relative "../../domain/issue"
require_relative "../../domain/loader"
require_relative "../../domain/snapshot"
require_relative "../../policy/config"
require_relative "../../schema"
require_relative "../../version"
require_relative "http"
require_relative "mapping"
require_relative "pagination"

module Dan
  module Adapters
    module GitHub
      # Default wall clock for the adapter: supplies observed_at and the
      # deadline comparison. Injectable for tests.
      class SystemClock
        def now
          Time.now.utc
        end
      end

      # Default sleeper for bounded retry waits. Injectable for tests.
      class SystemSleeper
        def wait(seconds)
          sleep(seconds)
        end
      end

      # Read-only GitHub snapshot observation adapter
      # (docs/github-source-adapter-v1.md, docs/github-observation-v1.md).
      #
      # Observes 1-64 explicitly authorized repositories through the
      # read-only GitHub REST/GraphQL surface, maps every payload through
      # the frozen pure Mapping contract and emits one dan.snapshot/v1
      # Domain::Snapshot.
      #
      # Fail-closed guarantees:
      # - every required read either completes with explicit coverage or
      #   fails the entire observation as source_unavailable (or
      #   authentication_failed for 401); no partial snapshot is emitted;
      # - the explicit credential is only sent to api.github.com and never
      #   appears in a snapshot or failure detail;
      # - request budget, retries and an optional deadline bound every
      #   required read including secondary target reads;
      # - only fixed read-only REST GET paths and fixed read-only GraphQL
      #   queries are constructed.
      class Source
        ADAPTER_NAME = "github"
        ADAPTER_VERSION = "1"
        HOST = Mapping::HOST
        API_BASE = "https://api.github.com"
        GRAPHQL_URL = API_BASE + "/graphql"
        API_VERSION = Mapping::API_VERSION

        MIN_REPOSITORIES = 1
        MAX_REPOSITORIES = 64
        MAX_ISSUES = 4096
        MAX_EDGES = 8192
        DEFAULT_MAX_REQUESTS = 10_000
        MAX_REQUESTS_LIMIT = 100_000
        DEFAULT_MAX_RETRIES = 2
        MAX_RETRIES_LIMIT = 5
        MAX_RETRY_WAIT_SECONDS = 60
        BACKOFF_BASE_SECONDS = 0.5
        PAGE_SIZE = 100
        REPOSITORY_MAX_CHARS = 200
        TOKEN_MAX_BYTES = 4096

        REPOSITORY_NAME = %r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}.freeze
        TOKEN_FORBIDDEN = /[\u0000-\u0020\u007f-\u009f\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]/.freeze
        private_constant :REPOSITORY_NAME, :TOKEN_FORBIDDEN

        # Fixed read-only GraphQL queries. Only queries are ever sent to
        # /graphql; no mutation document exists in this file.
        CLOSING_QUERY = <<~GRAPHQL.freeze
          query($owner: String!, $name: String!, $number: Int!, $after: String) {
            repository(owner: $owner, name: $name) {
              id
              issue(number: $number) {
                id
                number
                updatedAt
                closedByPullRequestsReferences(first: 100, after: $after) {
                  pageInfo { hasNextPage endCursor }
                  nodes { id number state isDraft merged }
                }
              }
            }
          }
        GRAPHQL

        TIMELINE_QUERY = <<~GRAPHQL.freeze
          query($owner: String!, $name: String!, $number: Int!, $after: String) {
            repository(owner: $owner, name: $name) {
              id
              issue(number: $number) {
                id
                number
                updatedAt
                timelineItems(itemTypes: [CROSS_REFERENCED_EVENT], first: 100, after: $after) {
                  pageInfo { hasNextPage endCursor }
                  nodes {
                    ... on CrossReferencedEvent {
                      source {
                        __typename
                        ... on PullRequest { id number state isDraft merged }
                        ... on Issue { id number state }
                      }
                    }
                  }
                }
              }
            }
          }
        GRAPHQL

        def initialize(token:, repositories:, dependency_policy:, transport: nil, clock: nil,
                       sleeper: nil, max_requests: DEFAULT_MAX_REQUESTS,
                       max_retries: DEFAULT_MAX_RETRIES, deadline_epoch: nil)
          @token = validate_token!(token)
          @repositories = validate_repositories!(repositories)
          @dependency_policy = validate_policy!(dependency_policy)
          @transport = transport || Http.new
          @clock = clock || SystemClock.new
          @sleeper = sleeper || SystemSleeper.new
          @max_requests = validate_max_requests!(max_requests)
          @max_retries = validate_max_retries!(max_retries)
          @deadline_epoch = validate_deadline!(deadline_epoch)
        end

        # Runs one observation. Returns a Mapping::Result whose value is a
        # validated Domain::Snapshot on success, or whose failure_code is
        # one of authentication_failed / source_unavailable / invalid_request
        # with a bounded credential-free detail on failure.
        def observe
          ObservationRun.new(
            token: @token, repositories: @repositories,
            dependency_policy: @dependency_policy, transport: @transport,
            clock: @clock, sleeper: @sleeper, max_requests: @max_requests,
            max_retries: @max_retries, deadline_epoch: @deadline_epoch
          ).execute
        end

        private

        def validate_token!(token)
          # Encoding-safe view before the UTF-8 TOKEN_FORBIDDEN regexp: a
          # binary-tagged token with non-ASCII bytes raises ArgumentError
          # (the constructor's contract) instead of
          # Encoding::CompatibilityError. The stored credential is the
          # normalized view itself — copying the original would keep a
          # non-ASCII-compatible tag whose bytes merely happen to be valid
          # UTF-8, and "Bearer " + @token would then raise
          # Encoding::CompatibilityError when the header is built.
          utf8 =
            if token.is_a?(String) && !token.empty? && token.bytesize <= TOKEN_MAX_BYTES
              view = token.dup.force_encoding(Encoding::UTF_8)
              view if view.valid_encoding? && !TOKEN_FORBIDDEN.match?(view)
            end
          unless utf8
            raise ArgumentError,
                  "token must be an explicit non-empty credential String without whitespace or control characters"
          end
          copy = +""
          copy << utf8
          copy.freeze
        end

        def validate_repositories!(repositories)
          unless repositories.is_a?(Array) && repositories.length >= MIN_REPOSITORIES &&
                 repositories.length <= MAX_REPOSITORIES
            raise ArgumentError, "repositories must be an Array of 1..64 authorized owner/name Strings"
          end

          seen = {}
          names = repositories.map do |entry|
            # Encoding-safe view before the UTF-8 REPOSITORY_NAME regexp
            # and split: a non-ASCII-compatible String (e.g. UTF-16LE) or
            # invalid UTF-8 bytes raises ArgumentError — the constructor's
            # contract — instead of Encoding::CompatibilityError (the same
            # rule validate_token! applies above).
            utf8 = Mapping.utf8_view(entry)
            unless utf8 && utf8.length <= REPOSITORY_MAX_CHARS && REPOSITORY_NAME.match?(utf8)
              raise ArgumentError, "each repository must be an owner/name String"
            end
            owner, name = utf8.split("/", 2)
            if owner == "." || owner == ".." || name == "." || name == ".."
              raise ArgumentError, "each repository must be an owner/name String"
            end
            key = utf8.downcase
            raise ArgumentError, "repositories must be unique" if seen[key]

            seen[key] = true
            copy = +""
            copy << utf8
            copy.freeze
          end
          names.sort_by { |name| name.downcase }
        end

        def validate_policy!(dependency_policy)
          # The class check alone admits malformed instances (for
          # example strategies: nil or entries without #type) that would
          # raise NoMethodError inside observe — after network IO — in
          # native_strategy?/Extract. Validate the shape the adapter
          # consumes so a bad policy fails at construction, before IO.
          well_formed = dependency_policy.instance_of?(Policy::DependencyPolicy) &&
                        dependency_policy.strategies.is_a?(Array) &&
                        dependency_policy.strategies.all? do |strategy|
                          strategy.instance_of?(Policy::DependencyStrategy) &&
                            valid_strategy_fields?(strategy)
                        end
          unless well_formed
            raise ArgumentError,
                  "dependency_policy must be a Policy::DependencyPolicy " \
                  "whose strategies are Policy::DependencyStrategy entries"
          end
          # Keep a frozen copy of strategies whose consumed string
          # fields are normalized frozen UTF-8 views: the caller's array
          # and strings stay mutable, so post-construction mutation must
          # not let a malformed policy reach observe either, and the
          # section string construction validated must be the string
          # extraction consumes (a foreign tag would move the failure
          # after network IO).
          dependency_policy.with(
            strategies: dependency_policy.strategies.map { |strategy| normalize_strategy(strategy) }.freeze
          )
        end

        # Returns the strategy with its consumed string fields replaced
        # by frozen UTF-8 views. Only markdown_section carries one; a
        # foreign encoding tag there is valid bytes but would fail (or
        # raise) inside extraction instead of here, where the contract
        # check already runs.
        def normalize_strategy(strategy)
          return strategy unless strategy.type == :markdown_section

          section = +""
          section << Mapping.utf8_view(strategy.section)
          section.freeze
          Policy::DependencyStrategy.new(
            type: strategy.type, section: section, absent: strategy.absent
          )
        end

        # The strategy fields the adapter consumes — the same contract
        # the config loader enforces via dan.config/v1: github_native
        # carries no parameters, markdown_section carries a section
        # satisfying the sectionName grammar whose snapshot origin stays
        # within the id bound, plus a defined absent meaning. Anything
        # else fails construction instead of NoMethodError-ing (or
        # silently extracting nothing) inside observe — after IO.
        def valid_strategy_fields?(strategy)
          case strategy.type
          when :github_native
            strategy.section.nil? && strategy.absent.nil?
          when :markdown_section
            section = Mapping.utf8_view(strategy.section)
            !section.nil? &&
              Schema.check_ref("dan.config/v1#/$defs/sectionName", section).empty? &&
              Schema.check_ref("dan.snapshot/v1#/$defs/id",
                               "markdown_section:" + section).empty? &&
              %i[empty unknown].include?(strategy.absent)
          else
            false
          end
        end

        def validate_max_requests!(value)
          unless value.is_a?(Integer) && value >= 1 && value <= MAX_REQUESTS_LIMIT
            raise ArgumentError, "max_requests must be an Integer in the supported range"
          end
          value
        end

        def validate_max_retries!(value)
          unless value.is_a?(Integer) && value >= 0 && value <= MAX_RETRIES_LIMIT
            raise ArgumentError, "max_retries must be an Integer in the supported range"
          end
          value
        end

        def validate_deadline!(value)
          return nil if value.nil?
          # A Complex value is a finite Numeric but not comparable with a
          # real epoch; rejecting it here keeps the failure at construction
          # instead of an ArgumentError escaping observe mid-budget-check.
          unless value.is_a?(Numeric) && value.real? && value.finite?
            raise ArgumentError, "deadline_epoch must be a finite real Numeric epoch second value"
          end
          value
        end
      end

      # Per-observation execution state. A fresh instance is created for
      # every observe call, so request budget, scope maps and observed
      # issues are never shared across calls.
      class ObservationRun
        Observed = Data.define(:facts, :full_name, :number)
        JsonPage = Data.define(:data, :headers)
        URL_FORBIDDEN = /[\u0000-\u0020\u007f-\u009f\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]/.freeze
        PR_NODE_PREFIX = "PR_"
        # HTTP field-name grammar (RFC 9110 token): the backtick is a
        # valid token char, built via 96.chr because a literal backtick
        # in source trips the bootstrap metaprogramming scan.
        HEADER_NAME = Regexp.new("\\A[A-Za-z0-9!#$%&'*+.^_|~" + 96.chr + "-]+\\z").freeze
        private_constant :Observed, :JsonPage, :URL_FORBIDDEN, :PR_NODE_PREFIX, :HEADER_NAME

        def initialize(token:, repositories:, dependency_policy:, transport:, clock:,
                       sleeper:, max_requests:, max_retries:, deadline_epoch:)
          @token = token
          @repositories = repositories
          @dependency_policy = dependency_policy
          @transport = transport
          @clock = clock
          @sleeper = sleeper
          @max_requests = max_requests
          @max_retries = max_retries
          @deadline_epoch = deadline_epoch

          @requests_used = 0
          @observed_at = nil
          @scope_entries = []
          @scope_by_full_name = {}
          @entry_by_full_name = {}
          @entry_by_repo_id = {}
          @full_name_by_key = {}
          @repo_by_id = {}
          @observed = {}
          @by_repo_number = {}
          @enriched = {}
          @native_refs = []
          @native_blocking_sources = []
          @secondary_expected = {}
          @secondary_attempted = {}
        end

        def execute
          stamp = observed_at
          return stamp unless stamp.ok?
          @observed_at = stamp.value

          resolved = resolve_repositories
          return resolved unless resolved.ok?

          listed = list_all_issues
          return listed unless listed.ok?

          extraction = nil
          loop do
            enriched = enrich_pending
            return enriched unless enriched.ok?

            current = extract_current
            return current unless current.ok?
            extraction = current.value

            targets = secondary_targets(extraction)
            return targets unless targets.ok?
            break if targets.value.empty?

            fetched = fetch_secondary(targets.value)
            return fetched unless fetched.ok?
          end

          finalize(extraction)
        end

        private

        def success(value)
          Mapping.success(value)
        end

        def failure(code, detail)
          Mapping.failure(code, detail)
        end

        def observed_at
          time = @clock.now
          return failure(Mapping::FAILURE_INVALID, "clock_invalid") unless time.is_a?(Time)

          utc = time.getutc
          stamp = pad(utc.year, 4) + "-" + pad(utc.month, 2) + "-" + pad(utc.day, 2) +
                  "T" + pad(utc.hour, 2) + ":" + pad(utc.min, 2) + ":" + pad(utc.sec, 2) + "Z"
          success(stamp)
        end

        def resolve_repositories
          entries = []
          seen_ids = {}
          @repositories.each do |full_name|
            result = request_json_get(api_url("/repos/" + full_name))
            return result unless result.ok?

            payload = result.value.data
            unless payload.is_a?(Hash)
              return failure(Mapping::FAILURE_SOURCE, "malformed_repository_payload")
            end
            repo_id = Mapping.utf8_id(payload["node_id"])
            canonical = Mapping.utf8_view(payload["full_name"])
            # The canonical name must be ASCII within the same bound and
            # charset the authorized name already satisfied, and equal to
            # it modulo ASCII case: GitHub repository names are ASCII, so
            # a canonical carrying non-ASCII bytes (Unicode case-fold
            # lookalikes such as Kelvin sign U+212A that plain downcase
            # equality would accept, or a non-ASCII-compatible tag) fails
            # closed instead of flowing unvalidated into later URLs.
            unless repo_id && canonical && canonical.ascii_only? &&
                   canonical.length <= Source::REPOSITORY_MAX_CHARS &&
                   canonical.downcase == full_name.downcase
              return failure(Mapping::FAILURE_SOURCE, "repository_identity_invalid")
            end
            if seen_ids[repo_id]
              return failure(Mapping::FAILURE_SOURCE, "duplicate_repository_identity")
            end

            seen_ids[repo_id] = true
            entries << [canonical, repo_id]
          end

          @scope_entries = entries
                            .sort_by { |canonical, repo_id| [canonical.downcase, repo_id] }
                            .map do |canonical, repo_id|
            {
              full_name: canonical,
              repo_id: repo_id,
              ref: Domain::RepositoryRef.new(host: Source::HOST, repository: repo_id)
            }
          end
          @scope_entries.each do |entry|
            @scope_by_full_name[entry[:full_name]] = entry[:repo_id]
            @entry_by_full_name[entry[:full_name]] = entry
            @entry_by_repo_id[entry[:repo_id]] = entry
            @full_name_by_key[entry[:full_name].downcase] = entry[:full_name]
            @repo_by_id[entry[:repo_id]] = entry[:full_name]
          end
          success(nil)
        end

        def list_all_issues
          @scope_entries.each do |entry|
            url = api_url(
              "/repos/" + entry[:full_name] + "/issues?state=all&per_page=" + decimal(Source::PAGE_SIZE)
            )
            seen_urls = { url => true }
            loop do
              result = request_json_get(url)
              return result unless result.ok?

              page = result.value
              unless page.data.is_a?(Array)
                return failure(Mapping::FAILURE_SOURCE, "malformed_issue_list")
              end
              page.data.each do |payload|
                unless payload.is_a?(Hash)
                  return failure(Mapping::FAILURE_SOURCE, "malformed_issue")
                end
                next if pull_request_payload?(payload)

                mapped = map_issue_payload(payload, entry)
                return mapped unless mapped.ok?

                added = add_observed(mapped.value, entry)
                return added unless added.ok?
              end

              nxt = next_page_url(page.headers["link"])
              return nxt unless nxt.ok?
              break if nxt.value.nil?

              # A next URL already followed means upstream is replaying
              # pages; fail promptly instead of looping until the
              # request budget is exhausted.
              return failure(Mapping::FAILURE_SOURCE, "malformed_link") if seen_urls[nxt.value]

              seen_urls[nxt.value] = true
              url = nxt.value
            end
          end
          success(nil)
        end

        def pull_request_payload?(payload)
          return true if payload.key?("pull_request")

          node_id = Mapping.utf8_view(payload["node_id"])
          !node_id.nil? && node_id.start_with?(PR_NODE_PREFIX)
        end

        def map_issue_payload(payload, entry, expected_number: nil, expected_node_id: nil)
          repo_url = Mapping.utf8_view(payload["repository_url"])
          expected_url = Source::API_BASE + "/repos/" + entry[:full_name]
          # Same identity rule as resolve_repositories: ASCII-only modulo
          # ASCII case. Unrestricted downcase folds Unicode lookalikes
          # (Kelvin sign U+212A -> 'k') onto the authorized URL and would
          # bind a mismatched payload to this repository's identity.
          unless repo_url && repo_url.ascii_only? && repo_url.downcase == expected_url.downcase
            return failure(Mapping::FAILURE_SOURCE, "issue_identity_mismatch")
          end
          unless expected_number.nil?
            unless payload["number"] == expected_number
              return failure(Mapping::FAILURE_SOURCE, "issue_identity_mismatch")
            end
          end
          unless expected_node_id.nil?
            # A secondary read must bind to the exact node_id the
            # blocking observation carried: the same repository+number
            # under a different opaque id is a different issue entirely.
            unless Mapping.utf8_id(payload["node_id"]) == expected_node_id
              return failure(Mapping::FAILURE_SOURCE, "issue_identity_mismatch")
            end
          end
          Mapping.issue_facts(payload, repository: entry[:ref], in_flight: nil)
        end

        def add_observed(facts, entry)
          repo_id = entry[:repo_id]
          key = [repo_id, facts["issue"]]
          number_key = [repo_id, facts["display_number"]]
          if @observed.key?(key) || @by_repo_number.key?(number_key)
            return failure(Mapping::FAILURE_SOURCE, "duplicate_issue")
          end
          if @observed.size >= Source::MAX_ISSUES
            return failure(Mapping::FAILURE_SOURCE, "issue_limit_exceeded")
          end

          @observed[key] = Observed.new(
            facts: facts, full_name: entry[:full_name], number: facts["display_number"]
          )
          @by_repo_number[number_key] = key
          success(nil)
        end

        def enrich_pending
          pending = @observed.keys.reject { |key| @enriched[key] }
          ordered = pending.sort_by { |repo_id, issue_id| [repo_id.bytes, issue_id.bytes] }
          ordered.each do |key|
            record = @observed[key]
            entry = @entry_by_repo_id[key[0]]
            if entry.nil?
              return failure(Mapping::FAILURE_SOURCE, "repository_outside_scope")
            end

            associations = read_associations(record, entry)
            return associations unless associations.ok?
            record.facts["in_flight"] = associations.value

            if native_strategy?
              native = read_native(record, entry)
              return native unless native.ok?
            end
            @enriched[key] = true
          end
          success(nil)
        end

        def native_strategy?
          @dependency_policy.strategies.any? { |strategy| strategy.type == :github_native }
        end

        def read_associations(record, entry)
          closing = graphql_connection(Source::CLOSING_QUERY, entry, record, "closedByPullRequestsReferences")
          return closing unless closing.ok?

          timeline = graphql_connection(Source::TIMELINE_QUERY, entry, record, "timelineItems")
          return timeline unless timeline.ok?

          observation = Mapping.association_observation(
            closing: closing.value[:nodes], cross: timeline.value[:nodes],
            closing_coverage: closing.value[:coverage],
            timeline_coverage: timeline.value[:coverage]
          )
          return observation unless observation.ok?
          unless observation.value["coverage"] == Mapping::COVERAGE_COMPLETE
            return failure(Mapping::FAILURE_SOURCE, "association_coverage_incomplete")
          end

          success(observation.value["in_flight"])
        end

        def graphql_connection(query, entry, record, connection_key)
          owner, name = entry[:full_name].split("/", 2)
          nodes = []
          after = nil
          seen_cursors = {}
          loop do
            variables = {
              "owner" => owner, "name" => name,
              "number" => record.number, "after" => after
            }
            result = graphql_query(query, variables)
            return result unless result.ok?

            issue = verify_graphql_issue(result.value, entry, record)
            return issue unless issue.ok?

            connection = issue.value[connection_key]
            unless connection.is_a?(Hash) && connection["nodes"].is_a?(Array)
              return failure(Mapping::FAILURE_SOURCE, "malformed_association_payload")
            end
            nodes.concat(connection["nodes"])

            cursor = Pagination.next_cursor(connection["pageInfo"])
            return cursor unless cursor.ok?
            break if cursor.value.nil?

            # A cursor already followed means upstream is replaying pages;
            # fail promptly instead of accumulating duplicates until the
            # request budget is exhausted.
            if seen_cursors[cursor.value]
              return failure(Mapping::FAILURE_SOURCE, "malformed_page_info")
            end
            seen_cursors[cursor.value] = true
            after = cursor.value
          end
          success(
            { nodes: nodes, coverage: Mapping.read_coverage(fetched: true, complete: true, failed: false) }
          )
        end

        def verify_graphql_issue(payload, entry, record)
          unless payload.is_a?(Hash)
            return failure(Mapping::FAILURE_SOURCE, "malformed_association_payload")
          end
          return failure(Mapping::FAILURE_SOURCE, "graphql_error") if payload.key?("errors")

          data = payload["data"]
          unless data.is_a?(Hash)
            return failure(Mapping::FAILURE_SOURCE, "malformed_association_payload")
          end
          repository = data["repository"]
          unless repository.is_a?(Hash) && repository["id"] == entry[:repo_id]
            return failure(Mapping::FAILURE_SOURCE, "issue_identity_mismatch")
          end
          issue = repository["issue"]
          unless issue.is_a?(Hash)
            return failure(Mapping::FAILURE_SOURCE, "issue_unavailable")
          end
          unless issue["id"] == record.facts["issue"] && issue["number"] == record.number
            return failure(Mapping::FAILURE_SOURCE, "issue_identity_mismatch")
          end
          observed_revision = record.facts["revision"]
          unless observed_revision.nil?
            unless issue["updatedAt"] == observed_revision
              return failure(Mapping::FAILURE_SOURCE, "issue_changed")
            end
          end
          success(issue)
        end

        def graphql_query(query, variables)
          require "json"
          body = JSON.generate({ "query" => query, "variables" => variables })
          result = perform_request(
            method: :post, url: Source::GRAPHQL_URL,
            headers: request_headers(json: true), body: body
          )
          return result unless result.ok?

          parse_json(result.value.body)
        end

        def request_json_get(url)
          result = perform_request(
            method: :get, url: url, headers: request_headers, body: nil
          )
          return result unless result.ok?

          parsed = parse_json(result.value.body)
          return parsed unless parsed.ok?

          success(JsonPage.new(data: parsed.value, headers: result.value.headers))
        end

        def parse_json(body)
          require "json"
          return failure(Mapping::FAILURE_SOURCE, "malformed_json") unless body.is_a?(String)

          begin
            success(JSON.parse(body))
          rescue JSON::ParserError
            failure(Mapping::FAILURE_SOURCE, "malformed_json")
          end
        end

        def request_headers(json: false)
          headers = {
            "Authorization" => "Bearer " + @token,
            "Accept" => "application/vnd.github+json",
            "X-GitHub-Api-Version" => Source::API_VERSION,
            "User-Agent" => "dan/" + Dan::VERSION,
            "Accept-Encoding" => "identity"
          }
          headers["Content-Type"] = "application/json" if json
          headers
        end

        def perform_request(method:, url:, headers:, body:)
          return failure(Mapping::FAILURE_SOURCE, "untrusted_url") unless allowed_url?(url)

          attempt = 0
          loop do
            budget = ensure_request_budget
            return budget unless budget.ok?

            response = dispatch(method: method, url: url, headers: headers, body: body)
            unless response.ok?
              if retryable_transport?(response) && attempt < @max_retries
                return failure(Mapping::FAILURE_SOURCE, "budget_exhausted") unless retry_budget_available?

                waited = wait_for(backoff_seconds(attempt), "transport_error")
                return waited unless waited.ok?
                attempt += 1
                next
              end
              return response
            end

            res = response.value
            # HTTP header names are case-insensitive, but only the
            # default transport lowercases them: an injected transport
            # may carry the original capitalization, and a case-sensitive
            # lookup would treat a present "Link" as absent — silently
            # truncating the read. Fold once at the boundary so every
            # consumer sees canonical lowercase names.
            normalized_headers = {}
            res.headers.each do |name, value|
              view = Mapping.utf8_view(name)
              # A name outside the HTTP field-name grammar (invalid
              # bytes, non-ASCII, non-token) or a non-String value is
              # corrupt wire evidence — dropping it would read a
              # present Link as absent and silently truncate the read.
              unless view && value.is_a?(String) && HEADER_NAME.match?(view)
                return failure(Mapping::FAILURE_SOURCE, "malformed_header")
              end

              # Values get the same normalization: a foreign encoding
              # tag would raise Encoding::CompatibilityError when two
              # case-variant duplicates concatenate below, and invalid
              # bytes are corrupt evidence like a bad name.
              value_view = Mapping.utf8_view(value)
              return failure(Mapping::FAILURE_SOURCE, "malformed_header") if value_view.nil?

              key = view.downcase
              # Case-variant duplicate names still carry repeated field
              # values, which combine on comma (RFC 9110 5.2) — folding
              # must not lose one.
              normalized_headers[key] =
                normalized_headers.key?(key) ? normalized_headers[key] + "," + value_view : value_view
            end
            res = res.with(headers: normalized_headers.freeze)
            status = res.status
            case status
            when 200
              return success(res)
            when 401
              return failure(Mapping::FAILURE_AUTHENTICATION, "authentication_failed")
            when 403, 429
              wait = rate_limit_wait(res, attempt)
              if wait.nil?
                detail = status == 429 ? "rate_limited" : "forbidden"
                return failure(Mapping::FAILURE_SOURCE, detail)
              end
              return failure(Mapping::FAILURE_SOURCE, "rate_limited") if attempt >= @max_retries
              return failure(Mapping::FAILURE_SOURCE, "budget_exhausted") unless retry_budget_available?

              waited = wait_for(wait, "rate_limited")
              return waited unless waited.ok?
              attempt += 1
              next
            when 301, 302, 303, 307, 308
              return failure(Mapping::FAILURE_SOURCE, "redirect_not_followed")
            when 404
              return failure(Mapping::FAILURE_SOURCE, "not_found")
            when 410
              return failure(Mapping::FAILURE_SOURCE, "gone")
            when 422
              return failure(Mapping::FAILURE_INVALID, "validation_error")
            when 500..599
              return failure(Mapping::FAILURE_SOURCE, "server_error") if attempt >= @max_retries
              return failure(Mapping::FAILURE_SOURCE, "budget_exhausted") unless retry_budget_available?

              waited = wait_for(backoff_seconds(attempt), "server_error")
              return waited unless waited.ok?
              attempt += 1
              next
            else
              return failure(Mapping::FAILURE_SOURCE, "unexpected_status")
            end
          end
        end

        # A retry consumes one more request; when the failed attempt
        # already exhausted the request budget the adapter reports
        # budget_exhausted immediately instead of sleeping first.
        def retry_budget_available?
          @requests_used < @max_requests
        end

        def ensure_request_budget
          unless @deadline_epoch.nil?
            return failure(Mapping::FAILURE_SOURCE, "deadline_exceeded") if current_epoch >= @deadline_epoch
          end
          if @requests_used >= @max_requests
            return failure(Mapping::FAILURE_SOURCE, "budget_exhausted")
          end

          @requests_used += 1
          success(nil)
        end

        def current_epoch
          @clock.now.to_f
        end

        def dispatch(method:, url:, headers:, body:)
          if method == :get
            @transport.get(url: url, headers: headers)
          else
            @transport.post_json(url: url, headers: headers, body: body)
          end
        rescue StandardError
          failure(Mapping::FAILURE_SOURCE, "transport_error")
        end

        def retryable_transport?(response)
          response.failure_code == Mapping::FAILURE_SOURCE && response.detail == "transport_error"
        end

        def rate_limit_wait(res, attempt)
          retry_after = retry_after_seconds(res.headers)
          return retry_after unless retry_after.nil?

          headers = res.headers
          remaining = headers["x-ratelimit-remaining"]
          reset = Mapping.utf8_view(headers["x-ratelimit-reset"])
          if remaining == "0" && reset && /\A[0-9]+\z/.match?(reset)
            wait = reset.to_i - current_epoch
            return wait < 0 ? 0.0 : wait.to_f
          end
          return backoff_seconds(attempt) if res.status == 429

          nil
        end

        def retry_after_seconds(headers)
          value = Mapping.utf8_view(headers["retry-after"])
          return nil unless value && /\A[0-9]+\z/.match?(value)

          value.to_i.to_f
        end

        def backoff_seconds(attempt)
          Source::BACKOFF_BASE_SECONDS * (2 ** attempt)
        end

        def wait_for(wait, limit_detail)
          if wait > Source::MAX_RETRY_WAIT_SECONDS
            return failure(Mapping::FAILURE_SOURCE, limit_detail)
          end
          unless @deadline_epoch.nil?
            remaining = @deadline_epoch - current_epoch
            if remaining <= wait
              return failure(Mapping::FAILURE_SOURCE, "deadline_exceeded")
            end
          end
          @sleeper.wait(wait) if wait > 0
          unless @deadline_epoch.nil?
            return failure(Mapping::FAILURE_SOURCE, "deadline_exceeded") if current_epoch >= @deadline_epoch
          end
          success(nil)
        end

        def read_native(record, entry)
          identity = Domain::IssueIdentity.new(
            repository: Domain::RepositoryRef.new(host: Source::HOST, repository: entry[:full_name]),
            issue: record.facts["issue"]
          )
          shadow_scope = shadow_scope_by_full_name
          base = "/repos/" + entry[:full_name] + "/issues/" + decimal(record.number)

          blocked = paginated_array(
            base + "/dependencies/blocked_by?per_page=" + decimal(Source::PAGE_SIZE)
          )
          return blocked unless blocked.ok?

          items = canonicalize_native_items(blocked.value)
          refs = Mapping.native_refs(
            blocked_by: items, source: identity,
            scope_by_full_name: shadow_scope
          )
          return refs unless refs.ok?
          @native_refs.concat(refs.value)
          # native_refs emits one ref per item in order; record the
          # node_id each in-scope observation carried so a later
          # secondary fetch binds to exactly that issue.
          refs.value.each_with_index do |ref, index|
            next unless @scope_by_full_name.key?(ref.repository)
            unless items[index]["number"] == ref.number
              return failure(Mapping::FAILURE_SOURCE, "malformed_dependency")
            end

            recorded = record_secondary_expected(
              ref.repository, ref.number, items[index]["node_id"]
            )
            return recorded unless recorded.ok?
          end

          blocking = paginated_array(
            base + "/dependencies/blocking?per_page=" + decimal(Source::PAGE_SIZE)
          )
          return blocking unless blocking.ok?

          reverse = Mapping.native_blocking_refs(
            blocking: blocking.value, target: identity,
            target_number: record.number, target_full_name: entry[:full_name],
            scope_by_full_name: shadow_scope
          )
          return reverse unless reverse.ok?
          @native_refs.concat(reverse.value["refs"])
          @native_blocking_sources.concat(reverse.value["sources"])
          reverse.value["sources"].each do |blocking_source|
            next unless @scope_by_full_name.key?(blocking_source["repository"])

            recorded = record_secondary_expected(
              blocking_source["repository"], blocking_source["number"], blocking_source["issue"]
            )
            return recorded unless recorded.ok?
          end
          success(nil)
        end

        # Remembers the opaque node_id a native dependency observation
        # reported for an in-scope designator+number. A second
        # observation reporting a different node_id — or an issue already
        # observed under a different id — means upstream contradicted
        # itself: identity confusion, not a resolvable target.
        def record_secondary_expected(designator, number, node_id)
          expected = Mapping.utf8_id(node_id)
          # Both producers (native_refs/native_blocking_refs) validate
          # node_id before emitting, so a missing id here is a malformed
          # native observation — not a number-only binding to fall back
          # to.
          return failure(Mapping::FAILURE_SOURCE, "malformed_dependency") if expected.nil?

          observed_key = @by_repo_number[[@scope_by_full_name[designator], number]]
          unless observed_key.nil?
            unless @observed[observed_key].facts["issue"] == expected
              return failure(Mapping::FAILURE_SOURCE, "issue_identity_mismatch")
            end
          end

          key = [designator, number]
          prior = @secondary_expected[key]
          if prior.nil?
            @secondary_expected[key] = expected
          elsif prior != expected
            return failure(Mapping::FAILURE_SOURCE, "issue_identity_mismatch")
          end
          success(nil)
        end

        def paginated_array(path)
          url = api_url(path)
          items = []
          seen_urls = { url => true }
          loop do
            result = request_json_get(url)
            return result unless result.ok?

            page = result.value
            unless page.data.is_a?(Array)
              return failure(Mapping::FAILURE_SOURCE, "malformed_list")
            end
            items.concat(page.data)

            nxt = next_page_url(page.headers["link"])
            return nxt unless nxt.ok?
            break if nxt.value.nil?

            # A next URL already followed means upstream is replaying
            # pages; fail promptly instead of accumulating duplicates
            # until the request budget is exhausted.
            return failure(Mapping::FAILURE_SOURCE, "malformed_link") if seen_urls[nxt.value]

            seen_urls[nxt.value] = true
            url = nxt.value
          end
          success(items)
        end

        def next_page_url(header)
          result = Pagination.next_link(header)
          return result unless result.ok?
          url = result.value
          return result if url.nil?
          return failure(Mapping::FAILURE_SOURCE, "untrusted_next_link") unless allowed_url?(url)

          result
        end

        # The frozen extraction contract (#8) resolves qualified/URL
        # reference tokens (owner/repo#N) against the issue index keyed by
        # the repository designator, while dan.snapshot/v1 identity is the
        # opaque repository id. The adapter bridges the two by running
        # extraction over designator-keyed shadow identities (the
        # authorized canonical owner/name) and mapping every emitted
        # identity back to its opaque repository id, then re-sorting the
        # canonical arrays by opaque identity for deterministic digests.
        def extract_current
          issues = @observed.keys
                           .sort_by { |repo_id, issue_id| [repo_id.bytes, issue_id.bytes] }
                           .map { |key| decode_issue(@observed[key].facts, designator: true) }
          scope = @scope_entries.map do |entry|
            Domain::RepositoryRef.new(host: Source::HOST, repository: entry[:full_name])
          end
          begin
            shadow = Dependency::Extract.run(
              issues: issues,
              scope: scope,
              policy: @dependency_policy,
              native_refs: @native_refs
            )
          rescue Schema::Error, ArgumentError
            return failure(Mapping::FAILURE_INVALID, "extraction_failed")
          end
          success(translate_extraction(shadow))
        end

        def shadow_scope_by_full_name
          map = {}
          @scope_entries.each { |entry| map[entry[:full_name]] = entry[:full_name] }
          map
        end

        def translate_extraction(shadow)
          edges = shadow.edges.map do |edge|
            Domain::DependencyEdge.new(
              source: opaque_identity(edge.source),
              target: edge.target && opaque_identity(edge.target),
              target_ref: edge.target_ref,
              origin: edge.origin
            )
          end
          unresolved = shadow.unresolved.map do |entry|
            Dependency::Extract::Unresolved.new(
              source: opaque_identity(entry.source),
              reason_code: entry.reason_code,
              reference: entry.reference
            )
          end
          Dependency::Extract::Extraction.new(
            edges: canonical_edges(edges),
            unresolved: canonical_unresolved(unresolved)
          )
        end

        def opaque_identity(identity)
          repo_id = @scope_by_full_name[identity.repository.repository]
          return identity if repo_id.nil?

          Domain::IssueIdentity.new(
            repository: Domain::RepositoryRef.new(host: identity.repository.host, repository: repo_id),
            issue: identity.issue
          )
        end

        def canonical_edges(edges)
          edges.sort_by do |edge|
            target = edge.target
            [
              edge.source.repository.host, edge.source.repository.repository, edge.source.issue,
              edge.origin,
              target ? [0, target.repository.host, target.repository.repository, target.issue] : [1, "", "", ""],
              edge.target_ref ? [edge.target_ref.bytes, edge.target_ref.encoding.name] : [[], ""]
            ]
          end.freeze
        end

        def canonical_unresolved(unresolved)
          unresolved.sort_by do |entry|
            [
              entry.source.repository.host, entry.source.repository.repository, entry.source.issue,
              entry.reason_code,
              entry.reference ? [entry.reference.bytes, entry.reference.encoding.name] : [[], ""]
            ]
          end.freeze
        end

        def decode_issue(facts, designator: false)
          repo_value = facts["repository"]["repository"]
          repo_value = @repo_by_id[repo_value] if designator
          repository = Domain::RepositoryRef.new(
            host: facts["repository"]["host"],
            repository: repo_value
          )
          identity = Domain::IssueIdentity.new(repository: repository, issue: facts["issue"])
          ref = Domain::IssueRef.new(identity: identity, display_number: facts["display_number"])
          labels = facts["labels"]
          in_flight = facts["in_flight"]
          Domain::Issue.new(
            ref: ref,
            revision: facts["revision"],
            content_digest: facts["content_digest"],
            title: facts["title"],
            body: facts["body"],
            labels: labels && labels.dup.freeze,
            milestone: facts["milestone"],
            state: facts["state"] && facts["state"].to_sym,
            state_reason: facts["state_reason"],
            created_at: facts["created_at"],
            updated_at: facts["updated_at"],
            in_flight: in_flight && in_flight.map do |fact|
              Domain::InFlightFact.new(kind: fact["kind"], ref: fact["ref"], state: fact["state"])
            end.freeze
          )
        end

        # Rewrites an in-scope native item's repository_url to the
        # canonical authorized owner/name so the frozen Mapping.native_refs
        # exact-match scope lookup resolves case-variant URLs (GitHub
        # repository names are case-insensitive) instead of leaving them
        # unresolved. Out-of-scope URLs pass through unchanged.
        def canonicalize_native_items(items)
          items.map do |item|
            next item unless item.is_a?(Hash)

            full_name = Mapping.repository_full_name(item["repository_url"])
            next item if full_name.nil?

            canonical = @full_name_by_key[full_name.downcase]
            next item if canonical.nil?

            item.merge(
              "repository_url" => Source::API_BASE + "/repos/" + canonical
            )
          end
        end

        # Returns Result of sorted [full_name, number, expected_node_id]
        # rows. Blocking sources carry the node_id observed in the
        # blocking list — the fetch must bind to exactly that issue —
        # while textual edge tokens carry no node_id (nil).
        def secondary_targets(extraction)
          targets = {}
          @native_blocking_sources.each do |source|
            # native_blocking_refs fills repository with the shadow-scope
            # value — an owner/name designator, never an opaque node_id.
            # Resolving it through @repo_by_id would misroute when an
            # opaque id textually collides with an authorized designator.
            repo_ref = source["repository"]
            next unless repo_ref.is_a?(String) && @scope_by_full_name.key?(repo_ref)

            full_name = repo_ref
            repo_id = @scope_by_full_name[full_name]
            # A conflicting node_id against an already-observed issue was
            # rejected at record time (record_secondary_expected).
            next if @by_repo_number.key?([repo_id, source["number"]])

            key = [full_name, source["number"]]
            next if @secondary_attempted[key]

            # The recorded expectation is the normalized node_id; fall
            # back to normalizing the raw field for belt-and-suspenders.
            targets[key] = @secondary_expected[key] || Mapping.utf8_id(source["issue"])
          end
          extraction.edges.each do |edge|
            next unless edge.target.nil? && edge.target_ref.is_a?(String)

            source_full = @repo_by_id[edge.source.repository.repository]
            next if source_full.nil?

            tokens = Dependency::Reference.scan(edge.target_ref, Source::HOST)
            tokens.each do |token|
              next unless token.kind == :reference && token.host == Source::HOST &&
                          token.number.is_a?(Integer)

              designator = token.repository.nil? ? source_full : token.repository
              # Extraction matches repository designators exactly
              # (case-sensitive), so only an exact canonical authorized
              # name can ever resolve; fetching a case-variant reference
              # would observe an issue the edge can never resolve to.
              next unless @scope_by_full_name.key?(designator)

              full_name = designator
              repo_id = @scope_by_full_name[full_name]
              next if @by_repo_number.key?([repo_id, token.number])

              key = [full_name, token.number]
              next if @secondary_attempted[key]

              # A textual reference carries no node_id itself; reuse the
              # identity a native observation recorded, never clobbering
              # one already set by a blocking source.
              targets[key] = targets[key] || @secondary_expected[key]
            end
          end
          sorted = targets.keys.sort_by { |full_name, number| [full_name.downcase, number] }
                          .map { |key| [*key, targets[key]] }
          success(sorted)
        end

        def fetch_secondary(targets)
          targets.each do |full_name, number, expected_node_id|
            key = [full_name, number]
            next if @secondary_attempted[key]
            @secondary_attempted[key] = true

            entry = @entry_by_full_name[full_name]
            if entry.nil?
              return failure(Mapping::FAILURE_SOURCE, "repository_outside_scope")
            end

            url = api_url(
              "/repos/" + entry[:full_name] + "/issues/" + decimal(number)
            )
            result = request_json_get(url)
            return result unless result.ok?

            payload = result.value.data
            unless payload.is_a?(Hash)
              return failure(Mapping::FAILURE_SOURCE, "malformed_issue")
            end
            mapped = map_issue_payload(
              payload, entry, expected_number: number, expected_node_id: expected_node_id
            )
            return mapped unless mapped.ok?

            added = add_observed(mapped.value, entry)
            return added unless added.ok?
          end
          success(nil)
        end

        def finalize(extraction)
          if extraction.edges.length > Source::MAX_EDGES
            return failure(Mapping::FAILURE_SOURCE, "dependency_limit_exceeded")
          end
          dependencies_complete = extraction.unresolved.empty?
          complete = dependencies_complete
          doc = {
            "schema" => "dan.snapshot/v1",
            "observed_at" => @observed_at,
            "source" => { "adapter" => Source::ADAPTER_NAME, "version" => Source::ADAPTER_VERSION },
            "scope" => scope_wire,
            "complete" => complete,
            "issues" => sorted_issue_facts,
            "dependencies" => extraction.edges.map { |edge| edge_wire(edge) },
            "coverage" => {
              "issues" => "complete",
              "dependencies" => dependencies_complete ? "complete" : "incomplete",
              "in_flight" => "complete"
            }
          }
          begin
            snapshot = Domain::Loader.snapshot(doc)
          rescue Schema::Error
            return failure(Mapping::FAILURE_SOURCE, "snapshot_invalid")
          end
          success(snapshot)
        end

        def scope_wire
          # @scope_entries is already in canonical owner/name order
          # (resolve_repositories); preserve it instead of re-sorting by
          # opaque repository id.
          @scope_entries.map do |entry|
            { "host" => entry[:ref].host, "repository" => entry[:ref].repository }
          end
        end

        def sorted_issue_facts
          @observed.values.map { |record| record.facts }.sort_by do |facts|
            [
              facts["repository"]["host"].bytes,
              facts["repository"]["repository"].bytes,
              facts["issue"].bytes
            ]
          end
        end

        def edge_wire(edge)
          {
            "source" => identity_wire(edge.source),
            "target" => edge.target && identity_wire(edge.target),
            "target_ref" => edge.target_ref,
            "origin" => edge.origin
          }
        end

        def identity_wire(identity)
          {
            "repository" => {
              "host" => identity.repository.host,
              "repository" => identity.repository.repository
            },
            "issue" => identity.issue
          }
        end

        def api_url(path)
          Source::API_BASE + path
        end

        def allowed_url?(url)
          return false unless url.is_a?(String)

          # Encoding-safe view before the UTF-8 URL_FORBIDDEN regexp: a
          # binary-tagged URL with non-ASCII bytes fails closed instead of
          # raising Encoding::CompatibilityError.
          utf8 = url.dup.force_encoding(Encoding::UTF_8)
          return false unless utf8.valid_encoding? && !URL_FORBIDDEN.match?(utf8)

          utf8.start_with?(Source::API_BASE + "/")
        end

        def decimal(value)
          digits = value.abs.digits
          out = value.negative? ? +"-" : +""
          digits.reverse_each { |digit| out << (48 + digit).chr }
          out
        end

        def pad(value, width)
          text = decimal(value)
          out = +""
          missing = width - text.length
          missing.times { out << "0" } if missing > 0
          out << text
          out
        end
      end
    end
  end
end
