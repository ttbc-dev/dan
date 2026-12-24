# frozen_string_literal: true

require_relative "taisan/wire"
require_relative "taisan/selector"

module Dan
  # Taisan Selector Protocol v1 wire mapping and bounded selector
  # executable semantics (technical-spec section 10, D-08). Pure mapping
  # helpers live in Wire; request/response semantics live in Selector.
  # The bounded adapter/executable is Adapters::TaisanSelector and
  # exe/dan-selector. Frozen contract: docs/taisan-wire-mapping-v1.md and
  # docs/taisan-selector-v1.md.
  module Taisan
  end
end
