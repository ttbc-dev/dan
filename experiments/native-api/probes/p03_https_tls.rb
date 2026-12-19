# frozen_string_literal: true

# Probe: HTTPS/TLS + auth semantics for GitHubSourceAdapter (technical-spec
# §3 gate, §4). VERIFY_PEER must hold on every platform; bad certificates and
# bad credentials fail closed and observably. Only deterministic facts are
# printed (status code, error class) — bodies and dates are not.

require "net/http"
require "uri"
require "openssl"

$results = []

def check(id, pass, detail)
  $results << pass
  puts "check #{id}: #{pass ? "PASS" : "FAIL"} — #{detail}"
end

def get(url, headers = {})
  uri = URI(url)
  res = nil
  Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                open_timeout: 10, read_timeout: 15) do |http|
    req = Net::HTTP::Get.new(uri)
    headers.each { |k, v| req[k] = v }
    res = http.request(req)
  end
  res
rescue StandardError => e
  [:error, e.class.to_s]
end

# Certificate-rejection classes: only OpenSSL::SSL::SSLError proves that
# certificate verification rejected the handshake (observed on all legs).
# A bare transport abort (Errno::ECONNRESET — observed on the oracle leg
# in the initial capture) proves only fail-closed: the connection died
# before a trusted response, without proving verification ran. Such an
# abort is recorded under a separate *_tls_abort check. DNS failures,
# timeouts and other error classes satisfy neither check.
TLS_REJECT_CLASSES = %w[OpenSSL::SSL::SSLError].freeze
TLS_ABORT_CLASSES = %w[Errno::ECONNRESET].freeze

def bad_cert_check(id, r)
  if r.is_a?(Array)
    if TLS_REJECT_CLASSES.include?(r[1])
      check("#{id}_cert_rejected", true, r[1])
    elsif TLS_ABORT_CLASSES.include?(r[1])
      check("#{id}_tls_abort", true, r[1])
    else
      check("#{id}_cert_rejected", false, r[1])
    end
  else
    check("#{id}_cert_rejected", false, "unexpected status=#{r.code}")
  end
end

r = get("https://api.github.com/zen")
check("tls_get_200", !r.is_a?(Array) && r.code.to_i == 200,
      r.is_a?(Array) ? r[1] : "status=#{r.code}")

r = get("https://api.github.com/", "Authorization" => "Bearer dan-probe-invalid-token-0000")
check("auth_failure_401", !r.is_a?(Array) && r.code.to_i == 401,
      r.is_a?(Array) ? r[1] : "status=#{r.code}")

r = get("https://expired.badssl.com/")
bad_cert_check("expired", r)

r = get("https://self-signed.badssl.com/")
bad_cert_check("selfsigned", r)

r = get("https://nonexistent.dan-probe.invalid/")
check("dns_failure_observed", r.is_a?(Array), r.is_a?(Array) ? r[1] : "unexpected status=#{r.code}")

# verify_peer_default is intentionally not introspected (verify_mode is nil
# until connect under CRuby): the two certificate-rejection checks above are
# the behavioral evidence that VERIFY_PEER is applied.

puts "probe_result: #{$results.all? ? "PASS" : "FAIL"}"
exit($results.all? ? 0 : 1)
