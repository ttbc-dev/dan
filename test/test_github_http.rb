# frozen_string_literal: true

require_relative "test_helper"
require "openssl"
require "socket"
require "timeout"
require "uri"

class TestGitHubHttp < Minitest::Test
  Http = Dan::Adapters::GitHub::Http
  Mapping = Dan::Adapters::GitHub::Mapping

  class FakeResponse
    def initialize(status:, headers: {}, chunks: [])
      @status = status
      @headers = headers
      @chunks = chunks
    end

    def code
      @status.to_s
    end

    def each_header
      @headers.each { |key, value| yield key, value }
    end

    def read_body
      raise @chunks if @chunks.is_a?(Exception)

      @chunks.each { |chunk| yield chunk }
    end
  end

  class FakeConnection
    attr_reader :requests

    def initialize(response)
      @response = response
      @requests = []
      @started = false
    end

    def started?
      @started
    end

    def start
      @started = true
      yield self
    end

    def request(req)
      @requests << req
      raise @response if @response.is_a?(Exception)

      yield @response
    end
  end

  class TestHttp < Http
    attr_accessor :fake_connection

    private

    def connect(_uri)
      @fake_connection
    end
  end

  # INV-001 (shadow a2d6500): timeout arguments must be finite positive
  # Numerics; invalid values raise ArgumentError instead of defeating the
  # finite-timeout bound on Net::HTTP.
  def test_transport_rejects_invalid_timeouts
    [nil, 0, -1, Float::INFINITY, Float::NAN, "10", true, Complex(1, 1), Complex(1, 0)].each do |bad|
      %i[open_timeout read_timeout write_timeout].each do |key|
        assert_raises(ArgumentError, "#{key}=#{bad.inspect}") do
          Http.new(**{ key => bad })
        end
      end
    end
    assert_instance_of Http, Http.new(open_timeout: 1, read_timeout: 0.5, write_timeout: 2)
  end

  def test_transport_rejects_untrusted_urls_and_headers
    http = TestHttp.new
    connection = FakeConnection.new(FakeResponse.new(status: 200, chunks: ["ok"]))
    http.fake_connection = connection
    headers = { "Authorization" => "Bearer token-abc" }

    bad_urls = [
      "http://api.github.com/repos/ttbc-dev/dan",
      "https://evil.example/repos/ttbc-dev/dan",
      "https://api.github.com.evil.example/x",
      "https://user:pass@api.github.com/repos/ttbc-dev/dan",
      "https://api.github.com/repos/ttbc-dev/dan#frag",
      "https://api.github.com/repos/ttbc-dev/dan\n",
      "https://api.github.com/repos/ttbc-dev/dan x",
      nil, 123, ""
    ]
    bad_urls.each do |url|
      result = http.get(url: url, headers: headers)
      refute result.ok?, url.inspect
      assert_equal "source_unavailable", result.failure_code, url.inspect
      assert_equal "invalid_url", result.detail, url.inspect
    end
    refute connection.started?, "invalid URL must fail before any connection is opened"

    valid_url = "https://api.github.com/repos/ttbc-dev/dan"
    [nil, "headers", { "X-Bad" => "a\r\nb" }, { "X-Empty" => "" }, { "X-Bad" => 1 }].each do |bad_headers|
      result = http.get(url: valid_url, headers: bad_headers)
      refute result.ok?, bad_headers.inspect
      assert_equal "invalid_request", result.failure_code
      assert_equal "invalid_headers", result.detail
    end

    body_result = http.post_json(url: "https://api.github.com/graphql", headers: headers, body: 123)
    refute body_result.ok?
    assert_equal "invalid_request", body_result.failure_code
    assert_equal "invalid_body", body_result.detail
    refute connection.started?
  end

  # INV-002 (shadow 57208463): transport URL and header guards are
  # encoding-safe; binary-tagged non-ASCII input fails closed instead of
  # raising Encoding::CompatibilityError.
  def test_transport_guards_fail_closed_on_binary_input
    http = TestHttp.new
    connection = FakeConnection.new(FakeResponse.new(status: 200, chunks: ["ok"]))
    http.fake_connection = connection

    binary_url = ("https://api.github.com/repos/ttbc-dev/dan?x=" + 0xFF.chr).b
    result = http.get(url: binary_url, headers: { "Authorization" => "Bearer t" })
    refute result.ok?
    assert_equal "source_unavailable", result.failure_code
    assert_equal "invalid_url", result.detail

    binary_header = ("Bearer " + 0xC3.chr).b
    header_result = http.get(url: "https://api.github.com/repos/ttbc-dev/dan",
                             headers: { "Authorization" => binary_header })
    refute header_result.ok?
    assert_equal "invalid_request", header_result.failure_code
    assert_equal "invalid_headers", header_result.detail

    # Binary-tagged ASCII-only input still passes the guards.
    ascii_ok = http.get(url: "https://api.github.com/repos/ttbc-dev/dan".b,
                        headers: { "Authorization" => "Bearer t".b })
    assert ascii_ok.ok?
  end

  # INV-001/INV-003 (shadow fec5df18): input whose bytes are valid UTF-8
  # under a non-ASCII-compatible tag is normalized to its UTF-8 view —
  # URI.parse, the API_BASE prefix check and net/http's header storage
  # all consume the normalized strings, never the foreign-tagged
  # originals.
  def test_transport_normalizes_foreign_tagged_url_and_headers
    http = TestHttp.new
    connection = FakeConnection.new(FakeResponse.new(status: 200, chunks: ["ok"]))
    http.fake_connection = connection

    foreign = ->(text) { text.dup.force_encoding(Encoding::UTF_16LE) }
    result = http.get(
      url: foreign.call("https://api.github.com/graphql"),
      headers: {
        "Authorization" => "Bearer t",
        foreign.call("X-Auth-Token") => foreign.call("x")
      }
    )
    assert result.ok?
    assert connection.started?
    request = connection.requests.last
    assert_equal "Bearer t", request["authorization"]
    assert_equal "x", request["x-auth-token"]
    assert_equal Encoding::UTF_8, request["x-auth-token"].encoding
  end

  # INV-018 (FIND-003): the real connection builder enables TLS peer
  # verification, finite timeouts, no proxy and no implicit Net::HTTP
  # retries.
  def test_transport_connection_uses_tls_verification_and_finite_timeouts
    http = Http.new
    http.send(:load_features)
    uri = URI.parse("https://api.github.com/repos/ttbc-dev/dan")
    connection = http.send(:connect, uri)
    assert_instance_of Net::HTTP, connection
    assert connection.use_ssl?
    assert_equal OpenSSL::SSL::VERIFY_PEER, connection.verify_mode
    assert_equal 443, connection.port
    assert_nil connection.proxy_address
    [connection.open_timeout, connection.read_timeout, connection.write_timeout].each do |timeout|
      assert_kind_of Numeric, timeout
      assert timeout.positive? && timeout.finite?, "timeout must be finite and positive"
    end
    assert_equal 0, connection.max_retries if connection.respond_to?(:max_retries)
  end

  def test_transport_bounds_response_and_maps_transport_errors
    headers = { "Authorization" => "Bearer token-abc" }
    url = "https://api.github.com/repos/ttbc-dev/dan"

    # Response capture: lowercase headers, bounded body, no redirect follow.
    response = FakeResponse.new(
      status: 302,
      headers: { "Location" => "https://api.github.com/other", "X-RateLimit-Remaining" => "1" },
      chunks: ["redirect"]
    )
    http = TestHttp.new(max_response_bytes: 8)
    connection = FakeConnection.new(response)
    http.fake_connection = connection
    result = http.get(url: url, headers: headers)
    assert result.ok?
    assert_equal 302, result.value.status
    assert_equal "https://api.github.com/other", result.value.headers["location"]
    assert_equal "1", result.value.headers["x-ratelimit-remaining"]
    assert_equal "redirect", result.value.body
    assert_equal 1, connection.requests.length
    request = connection.requests.first
    assert_equal "GET", request.method
    assert_equal "/repos/ttbc-dev/dan", request.path
    assert_equal "Bearer token-abc", request["Authorization"]

    # Oversized body fails closed without returning partial bytes.
    oversized = FakeResponse.new(status: 200, chunks: ["abc", "def"])
    http = TestHttp.new(max_response_bytes: 5)
    http.fake_connection = FakeConnection.new(oversized)
    too_large = http.get(url: url, headers: headers)
    refute too_large.ok?
    assert_equal "source_unavailable", too_large.failure_code
    assert_equal "response_too_large", too_large.detail

    # Exactly at the bound is accepted.
    at_bound = FakeResponse.new(status: 200, chunks: ["abcde"])
    http = TestHttp.new(max_response_bytes: 5)
    http.fake_connection = FakeConnection.new(at_bound)
    accepted = http.get(url: url, headers: headers)
    assert accepted.ok?
    assert_equal "abcde", accepted.value.body

    # Transport failures map to fixed credential-free details.
    cases = {
      EOFError.new("eof") => "transport_error",
      Timeout::Error.new("timeout") => "transport_error",
      Errno::ECONNRESET.new("reset") => "transport_error",
      SocketError.new("socket") => "transport_error",
      OpenSSL::SSL::SSLError.new("cert") => "tls_error"
    }
    cases.each do |exception, detail|
      fake = FakeResponse.new(status: 200, chunks: exception)
      http = TestHttp.new
      http.fake_connection = FakeConnection.new(fake)
      result = http.get(url: url, headers: headers)
      refute result.ok?, exception.class.name
      assert_equal "source_unavailable", result.failure_code
      assert_equal detail, result.detail
      refute_includes result.detail.to_s, "token-abc"
    end

    # A request-stage failure maps the same way.
    http = TestHttp.new
    http.fake_connection = FakeConnection.new(Errno::ECONNREFUSED.new("refused"))
    result = http.get(url: url, headers: headers)
    assert_equal "source_unavailable", result.failure_code
    assert_equal "transport_error", result.detail
  end
end
