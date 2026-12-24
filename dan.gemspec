# frozen_string_literal: true

require_relative "lib/dan/version"

Gem::Specification.new do |spec|
  spec.name = "dan"
  spec.version = Dan::VERSION
  spec.authors = ["TTBC"]
  spec.summary = "Deterministic, read-only Work Selection Engine"
  spec.description = "Dan selects actionable issues from a backlog according to explicit " \
                     "policy, returning prioritized candidates with explainable evidence."
  spec.homepage = "https://github.com/ttbc-dev/dan"
  spec.license = "MIT"
  spec.required_ruby_version = [">= 3.4", "< 4.1"]

  spec.files = Dir["lib/**/*.rb", "exe/*", "docs/**/*.md", "docs/pins/*.json", "schemas/**/*.json", "README.md", "LICENSE", "toolchain.json"]
  spec.bindir = "exe"
  spec.executables = ["dan", "dan-selector", "dan-mcp"]
  spec.require_paths = ["lib"]

  spec.add_development_dependency "minitest", ">= 5.0"
  spec.add_development_dependency "rake", ">= 13.0"
end
