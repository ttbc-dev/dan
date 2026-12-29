#!/usr/bin/env ruby
# frozen_string_literal: true

# Resolve the Dan source revision and the moving Spinel upstream revision once
# per compatibility run (issue #78). The resolved full commit SHA is the only
# value downstream platform jobs check out; a discovery failure is reported as
# a distinct infrastructure failure and never falls back to toolchain.json.

require "json"
require "open3"
require "time"
require "uri"

module DanSpinelUpstream
  SCHEMA = "dan.spinel-upstream-resolution/v1"
  SPINEL_REPOSITORY = "https://github.com/matz/spinel"
  SPINEL_API_REPO = "matz/spinel"
  DAN_REPOSITORY = "https://github.com/ttbc-dev/dan"
  DAN_API_REPO = "ttbc-dev/dan"
  FULL_SHA = /\A[0-9a-f]{40}\z/
  SAFE_REF = /\A[A-Za-z0-9][A-Za-z0-9._\/-]{0,99}\z/

  class ResolutionError < StandardError
    attr_reader :failure_class

    def initialize(message, failure_class: "infrastructure_discovery")
      super(message)
      @failure_class = failure_class
    end
  end

  module_function

  def sanitize_error(message)
    text = message.to_s.dup
    text.gsub!(/gh[pousr]_[A-Za-z0-9_]+/, "[REDACTED]")
    text.gsub!(/github_pat_[A-Za-z0-9_]+/, "[REDACTED]")
    text.gsub!(/Bearer\s+\S+/, "Bearer [REDACTED]")
    text.gsub!(/Authorization:\s*[^\n]*/i, "Authorization: [REDACTED]")
    text.gsub(/[[:cntrl:]]/, " ")
    text = text[0, 500] if text.length > 500
    text
  end

  def validate_ref!(value, label, allow_latest_release: false)
    ref = value.to_s
    return "main" if label == :dan && ref.empty?
    return "latest-release" if allow_latest_release && ref == "latest-release"

    if ref.match?(FULL_SHA)
      return ref
    end

    if ref.empty? || ref.length > 100 || !ref.match?(SAFE_REF) ||
       ref.include?("..") || ref.include?("//") || ref.start_with?("/", ".") ||
       ref.end_with?("/", ".") || ref.include?("@{") || ref.include?("\\")
      raise ResolutionError.new("unsafe or invalid #{label} ref: #{ref.inspect}", failure_class: "invalid_input")
    end
    ref
  end

  def validate_track!(track)
    value = track.to_s
    return value if %w[master stable].include?(value)

    raise ResolutionError.new("unsupported track: #{value.inspect}", failure_class: "invalid_input")
  end

  def encode_ref(ref)
    ref.gsub("/", "%2F")
  end

  def commit_info(api, repo, ref)
    document = api.get("repos/#{repo}/commits/#{encode_ref(ref)}")
    raise ResolutionError, "commit lookup returned no data for #{repo}@#{ref}" unless document.is_a?(Hash)

    sha = document["sha"].to_s
    tree = document.dig("commit", "tree", "sha").to_s
    unless sha.match?(FULL_SHA)
      raise ResolutionError, "commit lookup for #{repo}@#{ref} did not return a full SHA"
    end
    unless tree.match?(FULL_SHA)
      raise ResolutionError, "commit lookup for #{repo}@#{ref} did not return a full tree SHA"
    end

    {
      "commit" => sha,
      "tree_sha" => tree,
      "commit_at" => document.dig("commit", "committer", "date")
    }
  end

  def latest_published_release(api, repo)
    releases = api.get("repos/#{repo}/releases?per_page=50")
    raise ResolutionError, "release lookup returned no list for #{repo}" unless releases.is_a?(Array)

    release = releases.find do |entry|
      entry.is_a?(Hash) && entry["draft"] != true && entry["prerelease"] != true &&
        !entry["tag_name"].to_s.empty?
    end
    unless release
      raise ResolutionError, "no non-draft/non-prerelease release found for #{repo}"
    end

    release
  end

  def resolve_spinel(api, track:, upstream_ref:)
    ref = upstream_ref.to_s
    if !ref.empty?
      kind = ref.match?(FULL_SHA) ? "explicit-sha" : "explicit-ref"
      info = commit_info(api, SPINEL_API_REPO, ref)
      if kind == "explicit-sha" && info["commit"] != ref
        raise ResolutionError, "explicit Spinel SHA did not resolve exactly: #{ref} -> #{info['commit']}"
      end
      return {
        "repository" => SPINEL_REPOSITORY,
        "kind" => kind,
        "ref_name" => ref,
        "release_tag" => nil,
        "released_at" => nil,
        "html_url" => nil,
        "commit" => info["commit"],
        "tree_sha" => info["tree_sha"]
      }
    end

    if track == "master"
      info = commit_info(api, SPINEL_API_REPO, "master")
      return {
        "repository" => SPINEL_REPOSITORY,
        "kind" => "master",
        "ref_name" => "master",
        "release_tag" => nil,
        "released_at" => nil,
        "html_url" => nil,
        "commit" => info["commit"],
        "tree_sha" => info["tree_sha"]
      }
    end

    release = latest_published_release(api, SPINEL_API_REPO)
    tag = validate_ref!(release["tag_name"].to_s, :spinel_release_tag)
    info = commit_info(api, SPINEL_API_REPO, tag)
    {
      "repository" => SPINEL_REPOSITORY,
      "kind" => "stable-release",
      "ref_name" => tag,
      "release_tag" => tag,
      "released_at" => release["published_at"] || release["created_at"],
      "html_url" => release["html_url"],
      "commit" => info["commit"],
      "tree_sha" => info["tree_sha"]
    }
  end

  def resolve_dan(api, dan_ref:, event:, upstream_ref:)
    ref = dan_ref.to_s
    ref = "main" if ref.empty?
    if ref == "latest-release"
      unless event == "workflow_dispatch"
        raise ResolutionError.new("latest-release Dan probe is allowed only on workflow_dispatch",
                                  failure_class: "invalid_input")
      end
      if upstream_ref.to_s.empty?
        raise ResolutionError.new("latest-release Dan probe requires an explicit upstream_ref",
                                  failure_class: "invalid_input")
      end
      release = latest_published_release(api, DAN_API_REPO)
      tag = validate_ref!(release["tag_name"].to_s, :dan_release_tag)
      info = commit_info(api, DAN_API_REPO, tag)
      return {
        "repository" => DAN_REPOSITORY,
        "source" => "latest-published-release",
        "ref_name" => tag,
        "release_tag" => tag,
        "released_at" => release["published_at"] || release["created_at"],
        "html_url" => release["html_url"],
        "commit" => info["commit"],
        "tree_sha" => info["tree_sha"]
      }
    end

    info = commit_info(api, DAN_API_REPO, ref)
    if ref.match?(FULL_SHA) && info["commit"] != ref
      raise ResolutionError, "explicit Dan SHA did not resolve exactly: #{ref} -> #{info['commit']}"
    end
    {
      "repository" => DAN_REPOSITORY,
      "source" => ref == "main" ? "main" : "explicit-ref",
      "ref_name" => ref,
      "release_tag" => nil,
      "released_at" => nil,
      "html_url" => nil,
      "commit" => info["commit"],
      "tree_sha" => info["tree_sha"]
    }
  end

  def ruby_contract(toolchain)
    ruby = toolchain.fetch("ruby")
    matrix = ruby.fetch("compatibility_matrix").map { |entry| entry.fetch("version").to_s }
    oracle = ruby.fetch("oracle")
    oracle_version = oracle.fetch("version").to_s
    flags = Array(oracle.fetch("flags")).map(&:to_s)
    legs = matrix.map do |version|
      { "name" => "cruby-#{version}", "kind" => "cruby", "version" => version, "frozen" => false }
    end
    legs << {
      "name" => "oracle-#{oracle_version}",
      "kind" => "oracle",
      "version" => oracle_version,
      "frozen" => flags.include?("--enable-frozen-string-literal")
    }
    {
      "minimum_series" => ruby.fetch("minimum_series").to_s,
      "development_version" => ruby.dig("development", "version").to_s,
      "compatibility_matrix" => matrix,
      "oracle" => { "version" => oracle_version, "flags" => flags },
      "legs" => legs
    }
  end

  def resolve(track:, event:, upstream_ref:, dan_ref:, api:, toolchain:, now: Time.now.utc)
    validated_track = validate_track!(track)
    validated_upstream = upstream_ref.to_s.empty? ? "" : validate_ref!(upstream_ref, :upstream)
    validated_dan = validate_ref!(dan_ref, :dan, allow_latest_release: true)
    spinel = resolve_spinel(api, track: validated_track, upstream_ref: validated_upstream)
    dan = resolve_dan(api, dan_ref: validated_dan, event: event, upstream_ref: validated_upstream)
    {
      "schema" => SCHEMA,
      "status" => "resolved",
      "track" => validated_track,
      "requested" => {
        "event" => event.to_s,
        "upstream_ref" => validated_upstream,
        "dan_ref" => validated_dan
      },
      "resolved_at" => now.utc.iso8601,
      "dan" => dan,
      "spinel" => spinel,
      "ruby" => ruby_contract(toolchain)
    }
  end

  def failed_document(track:, event:, upstream_ref:, dan_ref:, error:, now: Time.now.utc)
    {
      "schema" => SCHEMA,
      "status" => "failed",
      "track" => track.to_s,
      "requested" => {
        "event" => event.to_s,
        "upstream_ref" => upstream_ref.to_s,
        "dan_ref" => dan_ref.to_s
      },
      "resolved_at" => now.utc.iso8601,
      "failure_class" => error.respond_to?(:failure_class) ? error.failure_class : "infrastructure_discovery",
      "error" => sanitize_error(error.message),
      "fallback_to_pinned" => false
    }
  end

  class GhApi
    def get(path)
      if path.include?("?")
        endpoint = path
        args = ["api", endpoint]
      else
        args = ["api", path]
      end
      stdout, stderr, status = Open3.capture3("gh", *args)
      unless status.success?
        message = sanitize_error(stderr.empty? ? "gh api #{path} failed with exit #{status.exitstatus}" : stderr)
        raise ResolutionError, "GitHub API discovery failed: #{message}"
      end
      JSON.parse(stdout)
    rescue JSON::ParserError => e
      raise ResolutionError, "GitHub API discovery returned invalid JSON: #{e.message}"
    rescue Errno::ENOENT
      raise ResolutionError, "gh CLI is required for GitHub API discovery"
    end
  end

  def write_outputs!(path, document)
    return if path.nil? || path.empty?

    lines = []
    if document["status"] == "resolved"
      spinel = document.fetch("spinel")
      dan = document.fetch("dan")
      ruby = document.fetch("ruby")
      values = {
        "resolution_status" => "resolved",
        "track" => document.fetch("track"),
        "spinel_kind" => spinel.fetch("kind"),
        "spinel_ref_name" => spinel.fetch("ref_name"),
        "spinel_release_tag" => spinel["release_tag"].to_s,
        "spinel_released_at" => spinel["released_at"].to_s,
        "spinel_html_url" => spinel["html_url"].to_s,
        "spinel_sha" => spinel.fetch("commit"),
        "spinel_tree_sha" => spinel.fetch("tree_sha"),
        "dan_ref" => dan.fetch("ref_name"),
        "dan_source" => dan.fetch("source"),
        "dan_release_tag" => dan["release_tag"].to_s,
        "dan_commit" => dan.fetch("commit"),
        "dan_tree_sha" => dan.fetch("tree_sha"),
        "development_version" => ruby.fetch("development_version"),
        "oracle_version" => ruby.dig("oracle", "version"),
        "compatibility_matrix_json" => JSON.generate(ruby.fetch("compatibility_matrix")),
        "ruby_legs_json" => JSON.generate(ruby.fetch("legs"))
      }
      values.each do |key, value|
        text = value.to_s
        raise ResolutionError, "unsafe output value for #{key}" if text.match?(/[\r\n\x00]/)
        lines << "#{key}=#{text}"
      end
    else
      lines << "resolution_status=failed"
      lines << "failure_class=#{document['failure_class']}"
    end
    File.open(path, "a", encoding: "utf-8") do |file|
      lines.each { |line| file.puts(line) }
    end
  end

  def main(argv)
    options = {
      "track" => "master", "event" => "workflow_dispatch", "upstream_ref" => "",
      "dan_ref" => "main", "out" => "", "outputs" => "", "toolchain" => "toolchain.json",
      "now" => nil
    }
    until argv.empty?
      arg = argv.shift
      case arg
      when "--track" then options["track"] = argv.shift.to_s
      when "--event" then options["event"] = argv.shift.to_s
      when "--upstream-ref" then options["upstream_ref"] = argv.shift.to_s
      when "--dan-ref" then options["dan_ref"] = argv.shift.to_s
      when "--out" then options["out"] = argv.shift.to_s
      when "--outputs" then options["outputs"] = argv.shift.to_s
      when "--toolchain" then options["toolchain"] = argv.shift.to_s
      when "--now" then options["now"] = argv.shift.to_s
      else
        warn "resolve.rb: unknown argument: #{arg}"
        return 64
      end
    end
    now = options["now"].to_s.empty? ? Time.now.utc : Time.parse(options["now"])
    toolchain = JSON.parse(File.read(options["toolchain"]))
    document = resolve(
      track: options["track"], event: options["event"],
      upstream_ref: options["upstream_ref"], dan_ref: options["dan_ref"],
      api: GhApi.new, toolchain: toolchain, now: now
    )
    write_outputs!(options["outputs"], document)
    write_json(options["out"], document) unless options["out"].empty?
    puts JSON.generate(document)
    0
  rescue ResolutionError => e
    document = failed_document(
      track: options["track"], event: options["event"],
      upstream_ref: options["upstream_ref"], dan_ref: options["dan_ref"],
      error: e, now: now || Time.now.utc
    )
    write_outputs!(options["outputs"], document)
    write_json(options["out"], document) unless options["out"].to_s.empty?
    warn JSON.generate(document)
    1
  rescue StandardError => e
    wrapped = ResolutionError.new(e.message)
    document = failed_document(
      track: options["track"], event: options["event"],
      upstream_ref: options["upstream_ref"], dan_ref: options["dan_ref"],
      error: wrapped, now: now || Time.now.utc
    )
    write_outputs!(options["outputs"], document)
    write_json(options["out"], document) unless options["out"].to_s.empty?
    warn JSON.generate(document)
    1
  end

  def write_json(path, document)
    File.write(path, JSON.pretty_generate(document) + "\n")
  end
end

if __FILE__ == $PROGRAM_NAME
  exit DanSpinelUpstream.main(ARGV.dup)
end
