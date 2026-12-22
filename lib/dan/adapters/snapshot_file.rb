# frozen_string_literal: true

require_relative "../domain/loader"
require_relative "../policy/data_source"

module Dan
  module Adapters
    # File-backed source adapter for a retained dan.snapshot/v1 document
    # (technical-spec sections 2, 4, 10). The live GitHub observation
    # adapter is issue #14; until it lands this explicit adapter is the
    # CLI's observation source: it bounds the file read, parses with the
    # strict duplicate-key JSON parser and decodes through the same
    # Domain::Loader.snapshot contract a live snapshot passes.
    #
    # Display-number addressing (OWNER/NAME#N) resolves through the
    # snapshot's stored scoped identities and captured display_number and
    # fails closed on ambiguity or no match. Every failure is a Result
    # failure code, never a fabricated snapshot or an empty issue list.
    module SnapshotFile
      MAX_SNAPSHOT_BYTES = 16 * 1024 * 1024
      MAX_JSON_NODES = 2_000_000
      MAX_DISPLAY_NUMBER = 18_446_744_073_709_551_615
      SCHEMA_ID = "dan.snapshot/v1"
      ADDRESS = /\A([A-Za-z0-9_.-]{1,100})\/([A-Za-z0-9_.-]{1,100})#([1-9][0-9]{0,19})\z/

      Result = Data.define(:value, :failure_code, :detail) do
        def ok?
          failure_code.nil?
        end
      end

      module_function

      # Reads and validates one snapshot file. Failure codes:
      # source_unavailable (read error), input_too_large, incompatible_protocol,
      # invalid_snapshot (parse or schema/loader violation).
      def read(path)
        text = read_text(path)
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

      # Resolves OWNER/NAME#N against the snapshot's stored identities and
      # captured display numbers. Zero matches is unresolvable; more than
      # one match (duplicate display numbers or duplicate repository names
      # across hosts) is ambiguous — both fail closed.
      def resolve_issue(snapshot, address)
        return failure("invalid_address", address) unless address.is_a?(String)

        matched = ADDRESS.match(address)
        return failure("invalid_address", address) if matched.nil?

        number = Integer(matched[3], 10)
        return failure("invalid_address", address) if number > MAX_DISPLAY_NUMBER

        repository = matched[1] + "/" + matched[2]
        matches = snapshot.issues.select do |issue|
          issue.identity.repository.repository == repository &&
            issue.display_number == number
        end
        return failure("unresolvable_issue_address", address) if matches.empty?
        return failure("ambiguous_issue_address", address) if matches.length > 1

        success(matches[0].ref)
      end

      # When the caller declares authorized repositories, the snapshot
      # scope must equal that set exactly: a snapshot covering fewer or
      # more repositories is a scope mismatch, never narrowed or widened
      # silently. Duplicate repository names across hosts are ambiguous.
      def check_scope(snapshot, repos)
        return success(nil) if repos.empty?

        scope_repos = snapshot.scope.map { |repo| repo.repository }
        if scope_repos.uniq.length != scope_repos.length
          return failure("scope_mismatch", { "reason" => "ambiguous_snapshot_scope" })
        end
        return success(nil) if scope_repos.sort == repos.sort

        failure("scope_mismatch", { "requested" => repos.sort, "scope" => scope_repos.sort })
      end

      def read_text(path)
        bytes =
          begin
            File.open(path, "rb") { |io| io.read(MAX_SNAPSHOT_BYTES + 1) }
          rescue SystemCallError, IOError => e
            return failure("source_unavailable", e.class.name)
          end
        bytes = "" if bytes.nil?
        return failure("input_too_large", MAX_SNAPSHOT_BYTES) if bytes.bytesize > MAX_SNAPSHOT_BYTES

        bytes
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
