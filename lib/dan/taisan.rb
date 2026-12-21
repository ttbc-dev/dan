# frozen_string_literal: true

require_relative "taisan/wire"

module Dan
  # Taisan Selector Protocol v1 wire mapping (technical-spec section 10,
  # D-08). Pure mapping helpers live in Wire; the bounded selector
  # executable (argv/stdin/stdout/deadline) is issue #18. Frozen contract:
  # docs/taisan-wire-mapping-v1.md.
  module Taisan
  end
end
