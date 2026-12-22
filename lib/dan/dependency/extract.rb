# frozen_string_literal: true

require_relative "../domain/dependency_edge"
require_relative "../readiness"
require_relative "../schema"
require_relative "reference"

module Dan
  module Dependency
    # Pure dependency extraction (technical-spec section 8,
    # docs/dependency-extraction-v1.md): normalizes GitHub-native
    # dependency records and configured Markdown sections into
    # dan.snapshot/v1 dependency edges. No network, process, environment,
    # clock or filesystem access. Data failures in the issue facts become
    # retained evidence, never silent drops; a NativeRef whose shape
    # violates the adapter contract (non-String raw) raises ArgumentError
    # at the boundary.
    module Extract
      # Extraction-level evidence that no edge can express: an unobserved
      # body, an absent section under the absent: unknown contract, an
      # unrepresentable raw token, or a native record naming an unobserved
      # source. reference retains the raw token or section name; nil when
      # there is nothing to retain.
      Unresolved = Data.define(:source, :reason_code, :reference)

      # The result for one run: canonical-ordered edges plus sorted
      # unresolved evidence.
      Extraction = Data.define(:edges, :unresolved)

      # One adapter-observed GitHub-native dependency record: the source
      # identity, the designator it names (nil repository means the
      # source's own repository), the display number and the raw token
      # retained as evidence.
      NativeRef = Data.define(:source, :host, :repository, :number, :raw)

      ORIGIN_NATIVE = "github_native"
      ORIGIN_PREFIX = "markdown_section:"
      private_constant :ORIGIN_PREFIX

      # Edge origins are dan.snapshot/v1 ids: a markdown_section strategy
      # whose configured section cannot form a schema-valid origin is an
      # invalid configuration, never an edge that cannot validate.
      ID_REF = "dan.snapshot/v1#/$defs/id"

      # dan.snapshot/v1 bounds target_ref at 512 bytes; a longer token
      # cannot be carried as evidence on an edge.
      MAX_REF_BYTES = 512

      CONTROL_CHARS = /[\u0000-\u001f\u007f-\u009f]/.freeze
      private_constant :CONTROL_CHARS

      REASON_BODY_UNOBSERVED = "body_unobserved"
      REASON_SECTION_ABSENT = "section_absent"
      REASON_UNREPRESENTABLE = "reference_unrepresentable"
      REASON_SOURCE_UNOBSERVED = "source_not_observed"
      private_constant :REASON_BODY_UNOBSERVED, :REASON_SECTION_ABSENT,
                       :REASON_UNREPRESENTABLE, :REASON_SOURCE_UNOBSERVED

      DEFAULT_NATIVE_REFS = [].freeze
      EMPTY_SORT_KEY = ""
      private_constant :DEFAULT_NATIVE_REFS, :EMPTY_SORT_KEY

      module_function

      # Extracts the normalized dependency graph for one observation.
      # `issues` are the observed issues, `scope` the authorized
      # RepositoryRef list — resolution never broadens it — and `policy`
      # the validated dependency policy. Native refs are only consumed
      # when a github_native strategy is configured. Inputs are never
      # mutated or frozen.
      def run(issues:, scope:, policy:, native_refs: DEFAULT_NATIVE_REFS)
        scope_keys = scope.map { |repo| [repo.host, repo.repository] }.freeze
        index = number_index(issues, scope_keys)

        observed = {}
        issues.each do |issue|
          repo = issue.identity.repository
          observed[issue.identity] = issue if scope_keys.include?([repo.host, repo.repository])
        end

        use_native = policy.strategies.any? { |strategy| strategy.type == :github_native }
        markdown_strategies = policy.strategies.select { |strategy| strategy.type == :markdown_section }
        check_markdown_origins!(policy.strategies)

        native_by_source = {}
        if use_native
          native_refs.each do |ref|
            unless ref.raw.is_a?(String)
              raise ArgumentError, "NativeRef#raw must be a String"
            end
            (native_by_source[ref.source] ||= []) << ref
          end
        end

        edges = []
        unresolved = []

        observed.values.sort_by { |issue| identity_key(issue.identity) }.each do |issue|
          extract_issue(
            issue, edges, unresolved,
            native_refs_for: use_native ? (native_by_source[issue.identity] || []) : nil,
            markdown_strategies: markdown_strategies,
            index: index, scope_keys: scope_keys
          )
        end

        if use_native
          native_refs.each do |ref|
            next if observed.key?(ref.source)

            unresolved << Unresolved.new(
              source: ref.source, reason_code: REASON_SOURCE_UNOBSERVED, reference: ref.raw
            )
          end
        end

        Extraction.new(edges: canonical_edges(edges), unresolved: canonical_unresolved(unresolved))
      end

      # Returns the section name as canonical UTF-8, or nil when the
      # injected policy's section is not a valid UTF-8 String (including
      # non-ASCII-compatible encoding tags such as UTF-16LE, which must
      # fail closed with Schema::Error rather than raising a concatenation
      # Encoding::CompatibilityError).
      def markdown_section_utf8(section)
        return nil unless section.is_a?(String) && section.encoding.ascii_compatible?

        utf8 = if section.encoding == Encoding::UTF_8
                 section
               else
                 section.dup.force_encoding(Encoding::UTF_8)
               end
        utf8.valid_encoding? ? utf8 : nil
      end

      # Every emitted edge must satisfy dan.snapshot/v1, so a markdown
      # strategy whose section cannot form a schema-valid origin
      # (the $defs/id bound) is an invalid configuration — rejected
      # fail-closed like every other semantic policy violation, for
      # injected policies that never pass through the config loader.
      def check_markdown_origins!(strategies)
        strategies.each_with_index do |strategy, index|
          next unless strategy.type == :markdown_section

          section = markdown_section_utf8(strategy.section)
          next if section &&
                  Schema.check_ref(ID_REF, ORIGIN_PREFIX + section).empty?

          raise Schema::Error.new(
            Schema::Violation.new(
              path: ["repository_policy", "dependencies", "strategies", index],
              code: "markdown_section origin violates the dan.snapshot/v1 id bound",
              detail: nil
            )
          )
        end
      end

      def extract_issue(issue, edges, unresolved, native_refs_for:, markdown_strategies:, index:, scope_keys:)
        if native_refs_for
          native_refs_for.each do |ref|
            append_token(
              edges, unresolved, issue, token_for_native(ref),
              ORIGIN_NATIVE, index, scope_keys
            )
          end
        end
        return if markdown_strategies.empty?

        if issue.body.nil?
          unresolved << Unresolved.new(
            source: issue.identity, reason_code: REASON_BODY_UNOBSERVED, reference: nil
          )
          return
        end
        markdown_strategies.each do |strategy|
          extract_markdown_section(issue, strategy, edges, unresolved, index, scope_keys)
        end
      end

      def extract_markdown_section(issue, strategy, edges, unresolved, index, scope_keys)
        section_name = markdown_section_utf8(strategy.section)
        unless section_name
          raise Schema::Error.new(
            Schema::Violation.new(
              path: ["repository_policy", "dependencies", "strategies"],
              code: "markdown_section origin violates the dan.snapshot/v1 id bound",
              detail: nil
            )
          )
        end

        lines = Readiness::Markdown.scan(issue.body)
        section = Readiness::Markdown.section_lines(lines, section_name)
        if section.count.zero?
          # An absent section proves no dependencies only when the
          # strategy's contract says an absent optional section means
          # empty and the body is observed; any other absence is retained
          # evidence (fail-closed).
          if strategy.absent != :empty
            unresolved << Unresolved.new(
              source: issue.identity, reason_code: REASON_SECTION_ABSENT,
              reference: section_name
            )
          end
          return
        end

        origin = ORIGIN_PREFIX + section_name
        Readiness::Markdown.structural_lines(section.lines).each do |line|
          Reference.scan(line.text, issue.identity.repository.host).each do |token|
            append_token(edges, unresolved, issue, token, origin, index, scope_keys)
          end
        end
      end

      def token_for_native(ref)
        unless ref.raw.is_a?(String)
          raise ArgumentError, "NativeRef#raw must be a String"
        end

        number = ref.number.is_a?(Integer) && ref.number >= 1 && ref.number <= Reference::MAX_NUMBER ? ref.number : nil
        kind = number ? :reference : :malformed
        Reference::Token.new(
          kind: kind, host: ref.host, repository: ref.repository, number: number, raw: ref.raw
        )
      end

      # Retention rules (docs/dependency-extraction-v1.md): a token that
      # cannot be carried as target_ref evidence becomes an unresolved
      # entry; everything else becomes an edge — resolved when the
      # designator and number name exactly one observed in-scope issue,
      # otherwise an unresolved edge with the raw token retained.
      def append_token(edges, unresolved, issue, token, origin, index, scope_keys)
        raw = token.raw
        # The control-character check reads the token as UTF-8 text:
        # bytes that are not valid UTF-8 are unrepresentable evidence,
        # not a regexp error (extraction contract: every data failure
        # becomes retained evidence).
        utf8 = raw.dup.force_encoding(Encoding::UTF_8)
        if raw.empty? || raw.bytesize > MAX_REF_BYTES ||
           !utf8.valid_encoding? || CONTROL_CHARS.match?(utf8)
          unresolved << Unresolved.new(
            source: issue.identity, reason_code: REASON_UNREPRESENTABLE, reference: raw
          )
          return
        end

        if token.kind == :reference
          designator = token.repository || issue.identity.repository.repository
          matches = index[[token.host, designator, token.number]]
          if matches && matches.length == 1
            edges << Domain::DependencyEdge.new(
              source: issue.identity, target: matches.first, target_ref: nil, origin: origin
            )
            return
          end
        end
        edges << Domain::DependencyEdge.new(
          source: issue.identity, target: nil, target_ref: raw, origin: origin
        )
      end

      # (host, repository designator, display_number) -> identities that
      # name it. More than one entry means a reference to that number is
      # ambiguous and cannot resolve.
      def number_index(issues, scope_keys)
        index = {}
        issues.each do |issue|
          next if issue.display_number.nil?

          repo = issue.identity.repository
          next unless scope_keys.include?([repo.host, repo.repository])

          key = [repo.host, repo.repository, issue.display_number]
          (index[key] ||= []) << issue.identity
        end
        index
      end

      # Canonical ordering (docs/dependency-extraction-v1.md): identical
      # semantic inputs yield identical arrays regardless of input order.
      # Exactly identical edges collapse; the same prerequisite expressed
      # by two strategies is retained with distinct origins.
      def canonical_edges(edges)
        unique = {}
        edges.each do |edge|
          key = [
            edge.source.repository.host, edge.source.repository.repository, edge.source.issue,
            edge.origin,
            edge.target && [
              edge.target.repository.host, edge.target.repository.repository, edge.target.issue
            ],
            edge.target_ref
          ]
          unique[key] ||= edge
        end
        unique.values.sort_by do |edge|
          target = edge.target
          [
            edge.source.repository.host, edge.source.repository.repository, edge.source.issue,
            edge.origin,
            target ? [0, target.repository.host, target.repository.repository, target.issue] : [1, EMPTY_SORT_KEY, EMPTY_SORT_KEY, EMPTY_SORT_KEY],
            edge.target_ref ? [edge.target_ref.bytes, edge.target_ref.encoding.name] : [[], ""]
          ]
        end.freeze
      end

      def canonical_unresolved(unresolved)
        unresolved.uniq.sort_by do |entry|
          [
            entry.source.repository.host, entry.source.repository.repository, entry.source.issue,
            entry.reason_code,
            entry.reference ? [entry.reference.bytes, entry.reference.encoding.name] : [[], ""]
          ]
        end.freeze
      end

      def identity_key(identity)
        [identity.repository.host, identity.repository.repository, identity.issue]
      end
    end
  end
end
