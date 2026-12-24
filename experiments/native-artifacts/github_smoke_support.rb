# frozen_string_literal: true

# Small pure helpers shared by the verification-only GitHub smoke driver.
module NativeArtifactSmoke
  # Redacts the explicit credential from any failure detail before it can
  # be written to an evidence log. The caller decides token_leaked from the
  # raw detail; the emitted text never contains the credential.
  def self.sanitize_failure_detail(detail, token)
    text = detail.nil? ? "" : detail.to_s
    return text if token.nil? || token.empty?

    text.gsub(token, "[REDACTED]")
  end
end
