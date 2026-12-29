#!/usr/bin/env ruby
# frozen_string_literal: true

# Inspect a built Dan .gem without installing it: print package metadata
# or the sorted package contents for release verification.
#
# Usage:
#   ruby experiments/release/gem_inspect.rb GEM_FILE metadata
#   ruby experiments/release/gem_inspect.rb GEM_FILE contents

require "json"
require "rubygems/package"

unless ARGV.length == 2 && %w[metadata contents].include?(ARGV[1])
  warn "usage: gem_inspect.rb GEM_FILE metadata|contents"
  exit 64
end
path, mode = ARGV

package = Gem::Package.new(path)
spec = package.spec

if mode == "contents"
  puts package.contents.sort
  exit 0
end

deps = lambda do |collection|
  collection.map do |dep|
    {
      "name" => dep.name,
      "requirement" => dep.requirement.to_s,
      "type" => dep.type.to_s
    }
  end.sort_by { |dep| [dep["name"], dep["requirement"]] }
end

metadata = {
  "name" => spec.name,
  "version" => spec.version.to_s,
  "license" => spec.license,
  "licenses" => spec.licenses,
  "executables" => spec.executables.sort,
  "bindir" => spec.bindir,
  "require_paths" => spec.require_paths,
  "required_ruby_version" => spec.required_ruby_version.to_s,
  "runtime_dependencies" => deps.call(spec.runtime_dependencies),
  "development_dependencies" => deps.call(spec.development_dependencies),
  "files" => spec.files.sort,
  "contents" => package.contents.sort
}
puts JSON.pretty_generate(metadata)
