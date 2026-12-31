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
  spec.licenses = ["MIT", "Apache-2.0"]
  spec.metadata["license_expression"] = "MIT OR Apache-2.0"
  spec.required_ruby_version = [">= 3.4", "< 4.2"]

  # Deliberate user-facing package allowlist. Internal audit reports, results,
  # pins, release/packaging working documents, examples, tests and experiments
  # stay in the source tree and are not shipped in the gem.
  runtime_files = Dir["lib/**/*.rb", "exe/*", "schemas/**/*.json"].sort
  legal_files = %w[LICENSE-MIT LICENSE-APACHE NOTICE THIRD_PARTY.md] +
                Dir["licenses/*"].sort
  user_docs = %w[
    docs/availability-v1.md
    docs/cli-v1.md
    docs/compatibility-policy.md
    docs/custom-rule-host-v1.md
    docs/dan-v0.1-product-spec.md
    docs/dependency-extraction-v1.md
    docs/dependency-resolution-v1.md
    docs/github-observation-v1.md
    docs/github-source-adapter-v1.md
    docs/licensing.md
    docs/mcp-v1.md
    docs/native-artifacts-v0.1-user.md
    docs/native-artifacts-v1.md
    docs/priority-ranking-v1.md
    docs/readiness-builtins-v1.md
    docs/release-notes-v0.1.0.md
    docs/release-notes-v0.1.1.md
    docs/release-notes-v0.1.2.md
    docs/selection-service-v1.md
    docs/taisan-selector-v1.md
    docs/taisan-wire-mapping-v1.md
    docs/technical-spec-v0.1.md
    docs/usage-v0.1.md
  ]
  spec.files = runtime_files + legal_files + user_docs +
               %w[README.md toolchain.json]
  spec.bindir = "exe"
  spec.executables = ["dan", "dan-selector", "dan-mcp"]
  spec.require_paths = ["lib"]

  spec.add_development_dependency "minitest", ">= 5.0"
  spec.add_development_dependency "rake", ">= 13.0"
end
