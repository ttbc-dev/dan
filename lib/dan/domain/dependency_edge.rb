# frozen_string_literal: true

module Dan
  module Domain
    # A normalized observed dependency edge: source and target identities,
    # extraction provenance, and the raw reference retained as evidence
    # when the target could not be resolved (technical-spec section 8).
    DependencyEdge = Data.define(:source, :target, :target_ref, :origin) do
      def resolvable?
        !target.nil?
      end
    end
  end
end
