# frozen_string_literal: true

module Dan
  module Domain
    # Scoped opaque repository identity: host instance plus stable opaque
    # repository id (technical-spec section 4, Taisan RepositoryRef).
    RepositoryRef = Data.define(:host, :repository)

    # Pure scoped issue identity. Equality and hashing cover only
    # (host, repository, issue): display number, title and URL never
    # define identity.
    IssueIdentity = Data.define(:repository, :issue)

    # Wire reference pairing an identity with its captured display number.
    # The display number is retained for Taisan exclusion matching but is
    # metadata, so equality and hashing ignore it.
    IssueRef = Data.define(:identity, :display_number) do
      def ==(other)
        other.is_a?(IssueRef) && other.identity == identity
      end
      alias eql? ==
      def hash
        identity.hash
      end
    end
  end
end
