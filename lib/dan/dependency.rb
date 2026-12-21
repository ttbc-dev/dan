# frozen_string_literal: true

require_relative "dependency/reference"
require_relative "dependency/extract"
require_relative "dependency/resolver"

module Dan
  # Extraction strategies + deterministic resolver (spec §2, §8).
  # Extraction normalizes GitHub-native dependency records and configured
  # Markdown sections into dan.snapshot/v1 edges (frozen contract:
  # docs/dependency-extraction-v1.md); graph resolution semantics belong
  # to Core.
  module Dependency
  end
end
