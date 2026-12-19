# frozen_string_literal: true

require_relative "policy/config"
require_relative "policy/condition"
require_relative "policy/data_source"
require_relative "policy/loader"
require_relative "policy/resolver"

module Dan
  # Strict config schema, merging and predicate evaluator (spec §2, §5).
  module Policy
  end
end
