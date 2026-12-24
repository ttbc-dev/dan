# frozen_string_literal: true

require_relative "../domain/loader"
require_relative "../policy/data_source"
require_relative "../schema"

module Dan
  module Adapters
    # File-backed source adapter for a retained dan.snapshot/v1 document
    # (technical-spec sections 2, 4, 10). The live GitHub observation
    # adapter is issue #14; until it lands this explicit adapter is the
    # CLI's observation source: it bounds the file read, parses with the
    # strict duplicate-key JSON parser and decodes through the same
    # Domain::Loader.snapshot contract a live snapshot passes.
    #
    # Repository designators (OWNER/NAME) and display-number addressing
    # (OWNER/NAME#N) resolve through the source adapter's explicit
    # repository map (--repo-map PATH), which binds OWNER/NAME to the
    # snapshot's scoped (host, repository) identity — the frozen GitHub
    # observation contract stores opaque repository ids there, never
    # owner/name. Without a map, only an exact stored repository
    # designator match resolves (synthetic/local snapshots); opaque-id
    # snapshots fail closed instead of being guessed. Every failure is a
    # Result failure code, never a fabricated snapshot or an empty issue
    # list.
    module SnapshotFile
      MAX_SNAPSHOT_BYTES = 16 * 1024 * 1024
      MAX_JSON_NODES = 2_000_000
      MAX_REPO_MAP_BYTES = 64 * 1024
      MAX_REPO_MAP_NODES = 4096
      MAX_REPO_MAP_ENTRIES = 64
      MAX_DISPLAY_NUMBER = 18_446_744_073_709_551_615
      SCHEMA_ID = "dan.snapshot/v1"
      REPO_DESIGNATOR = /\A[A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100}\z/
      ADDRESS = /\A([A-Za-z0-9_.-]{1,100})\/([A-Za-z0-9_.-]{1,100})#([1-9][0-9]{0,19})\z/

      Result = Data.define(:value, :failure_code, :detail) do
        def ok?
          failure_code.nil?
        end
      end

      module_function

      # Reads and validates one snapshot file. Failure codes:
      # source_unavailable (read error), input_too_large, incompatible_protocol,
      # invalid_snapshot (parse or schema/loader violation). With
      # require_regular: true the path must resolve to a regular file and is
      # opened non-blocking, so special files cannot stall the read.
      def read(path, require_regular: false)
        text = read_bounded(path, MAX_SNAPSHOT_BYTES, require_regular: require_regular)
        return text if text.is_a?(Result)

        data =
          begin
            Policy::DataSource.load_json(
              text, max_bytes: MAX_SNAPSHOT_BYTES, max_nodes: MAX_JSON_NODES
            )
          rescue Schema::Error => e
            return failure("invalid_snapshot", e.violations)
          end

        if data.is_a?(Hash) && data["schema"].is_a?(String) && data["schema"] != SCHEMA_ID
          return failure("incompatible_protocol", data["schema"])
        end

        snapshot =
          begin
            Domain::Loader.snapshot(data)
          rescue Schema::Error => e
            return failure("invalid_snapshot", e.violations)
          end
        success(snapshot)
      end

      # Reads and validates an explicit repository map: a bounded strict
      # JSON object binding each OWNER/NAME designator to a scoped
      # dan.snapshot/v1 repository identity {host, repository}. Failure
      # codes: source_unavailable, input_too_large, invalid_repo_map.
      def read_repo_map(path)
        text = read_bounded(path, MAX_REPO_MAP_BYTES)
        return text if text.is_a?(Result)

        data =
          begin
            Policy::DataSource.load_json(
              text, max_bytes: MAX_REPO_MAP_BYTES, max_nodes: MAX_REPO_MAP_NODES
            )
          rescue Schema::Error => e
            return failure("invalid_repo_map", e.violations)
          end

        parse_repo_map(data)
      end

      def parse_repo_map(data)
        violations = []
        if !data.is_a?(Hash)
          violations << Schema::Violation.new(
            path: ["$"], code: "repository map must be an object", detail: nil
          )
          return failure("invalid_repo_map", violations)
        end
        if data.size > MAX_REPO_MAP_ENTRIES
          violations << Schema::Violation.new(
            path: ["$"], code: "repository map exceeds the entry bound",
            detail: MAX_REPO_MAP_ENTRIES
          )
        end
        mapped = {}
        data.each do |designator, entry|
          unless designator.is_a?(String) && REPO_DESIGNATOR.match?(designator)
            violations << Schema::Violation.new(
              path: ["$"], code: "invalid repository designator", detail: nil
            )
            next
          end
          begin
            Schema.assert_ref!("dan.snapshot/v1#/$defs/repository", entry)
          rescue Schema::Error => e
            e.violations.each do |violation|
              violations << Schema::Violation.new(
                path: [designator] + violation.path,
                code: violation.code, detail: violation.detail
              )
            end
            next
          end
          mapped[designator] = Domain::RepositoryRef.new(
            host: entry["host"], repository: entry["repository"]
          )
        end
        return failure("invalid_repo_map", violations) unless violations.empty?

        success(mapped.freeze)
      end

      # Resolves an OWNER/NAME designator to a scoped repository identity.
      # With a repository map, only mapped designators resolve and the
      # mapped identity must belong to the snapshot scope; without a map,
      # only an exact stored repository designator match resolves. Zero
      # matches is unresolvable, more than one scope entry is ambiguous.
      def resolve_repository(snapshot, designator, repo_map: nil)
        if repo_map
          ref = repo_map[designator]
          return failure("unresolvable_repo", designator) if ref.nil?
          unless snapshot.scope.include?(ref)
            return failure("unresolvable_repo", designator)
          end

          return success(ref)
        end
        matches = snapshot.scope.select { |repo| repo.repository == designator }
        return failure("unresolvable_repo", designator) if matches.empty?
        return failure("ambiguous_repo", designator) if matches.length > 1

        success(matches[0])
      end

      # Resolves OWNER/NAME#N through the source adapter's repository
      # resolution and the snapshot's captured display numbers. Zero
      # matches is unresolvable; more than one match is ambiguous — both
      # fail closed.
      def resolve_issue(snapshot, address, repo_map: nil)
        return failure("invalid_address", address) unless address.is_a?(String)

        matched = ADDRESS.match(address)
        return failure("invalid_address", address) if matched.nil?

        number = Integer(matched[3], 10)
        return failure("invalid_address", address) if number > MAX_DISPLAY_NUMBER

        designator = matched[1] + "/" + matched[2]
        repository = resolve_repository(snapshot, designator, repo_map: repo_map)
        unless repository.ok?
          return failure("unresolvable_issue_address", address) if repository.failure_code == "unresolvable_repo"

          return failure("ambiguous_issue_address", address)
        end

        matches = snapshot.issues.select do |issue|
          issue.identity.repository == repository.value &&
            issue.display_number == number
        end
        return failure("unresolvable_issue_address", address) if matches.empty?
        return failure("ambiguous_issue_address", address) if matches.length > 1

        success(matches[0].ref)
      end

      # When the caller declares authorized repositories, every designator
      # resolves through the source adapter and the resolved scope must
      # equal the snapshot scope exactly: a snapshot covering fewer or
      # more repositories is a scope mismatch, never narrowed or widened
      # silently.
      def check_scope(snapshot, repos, repo_map: nil)
        return success(nil) if repos.empty?

        requested = []
        repos.each do |designator|
          resolved = resolve_repository(snapshot, designator, repo_map: repo_map)
          return resolved unless resolved.ok?

          requested << resolved.value
        end
        if requested.uniq.length != requested.length
          return failure("scope_mismatch", { "reason" => "duplicate_resolved_repository" })
        end

        requested_pairs = requested.map { |repo| [repo.host, repo.repository] }.sort
        scope_pairs = snapshot.scope.map { |repo| [repo.host, repo.repository] }.sort
        return success(nil) if requested_pairs == scope_pairs

        failure(
          "scope_mismatch",
          {
            "requested" => requested_pairs.map { |pair| { "host" => pair[0], "repository" => pair[1] } },
            "scope" => scope_pairs.map { |pair| { "host" => pair[0], "repository" => pair[1] } }
          }
        )
      end

      def read_bounded(path, max_bytes, require_regular: false)
        bytes =
          begin
            if require_regular
              read_regular_bytes(path, max_bytes)
            else
              File.open(path, "rb") { |io| io.read(max_bytes + 1) }
            end
          rescue SystemCallError, IOError => e
            return failure("source_unavailable", e.class.name)
          end
        bytes = "" if bytes.nil?
        return failure("input_too_large", max_bytes) if bytes.bytesize > max_bytes

        bytes
      end

      # Reads at most max_bytes + 1 bytes from a regular file without
      # blocking on special files. A non-regular path is rejected by stat
      # before open, and the opened descriptor is re-checked after a
      # non-blocking open to close the stat/open race. Symlinks resolving
      # to regular files are accepted.
      def read_regular_bytes(path, max_bytes)
        raise Errno::EINVAL, path unless File.stat(path).file?

        File.open(path, File::RDONLY | File::NONBLOCK | File::BINARY) do |io|
          raise Errno::EINVAL, path unless io.stat.file?

          io.read(max_bytes + 1)
        end
      end

      def success(value)
        Result.new(value: value, failure_code: nil, detail: nil)
      end

      def failure(code, detail = nil)
        Result.new(value: nil, failure_code: code, detail: detail)
      end
    end
  end
end
