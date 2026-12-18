# frozen_string_literal: true

module Dan
  module Domain
    # Deep-freezes decoded input so every container reachable from a domain
    # value is immutable. Scalars are frozen in place.
    def self.deep_freeze(node)
      case node
      when Hash
        node.each do |key, value|
          deep_freeze(key)
          deep_freeze(value)
        end
        node.freeze
      when Array
        node.each { |value| deep_freeze(value) }
        node.freeze
      else
        node.freeze
      end
      node
    end
  end
end
