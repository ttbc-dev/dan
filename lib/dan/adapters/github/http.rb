# frozen_string_literal: true

require_relative "mapping"

module Dan
  module Adapters
    module GitHub
      # Read-only HTTPS transport for api.github.com
      # (docs/github-source-adapter-v1.md). This is the explicit network IO
      # boundary of the GitHub source adapter; the pure mapping module and
      # the observation logic stay transport-injectable.
      #
      # Guarantees:
      # - only https://api.github.com/ URLs are accepted (no other host,
      #   no userinfo, no fragment, no control characters or whitespace),
      #   so the explicit credential is never sent elsewhere;
      # - redirects are never followed implicitly (a 3xx is returned as a
      #   Response for the caller to classify fail-closed);
      # - response bodies are bounded at read time and timeouts are finite;
      # - transport failures map to fixed, credential-free failure details.
      #
      # The stdlib features (net/http, openssl, uri) are loaded lazily on
      # the first request so require "dan" performs no external feature
      # load.
      class Http
        Response = Data.define(:status, :headers, :body)

        HOST = "api.github.com"
        API_BASE = "https://api.github.com/"
        DEFAULT_MAX_RESPONSE_BYTES = 4 * 1024 * 1024
        DEFAULT_OPEN_TIMEOUT = 10
        DEFAULT_READ_TIMEOUT = 30
        DEFAULT_WRITE_TIMEOUT = 10

        URL_FORBIDDEN = /[\u0000-\u0020\u007f-\u009f\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]/.freeze
        HEADER_FORBIDDEN = /[\u0000-\u001f\u007f-\u009f]/.freeze
        private_constant :URL_FORBIDDEN, :HEADER_FORBIDDEN

        # Raised internally to abort an oversized response body read.
        class ResponseTooLarge < StandardError; end

        def initialize(max_response_bytes: DEFAULT_MAX_RESPONSE_BYTES,
                       open_timeout: DEFAULT_OPEN_TIMEOUT,
                       read_timeout: DEFAULT_READ_TIMEOUT,
                       write_timeout: DEFAULT_WRITE_TIMEOUT)
          unless max_response_bytes.is_a?(Integer) && max_response_bytes >= 1
            raise ArgumentError, "max_response_bytes must be a positive Integer"
          end
          @max_response_bytes = max_response_bytes
          @open_timeout = validate_timeout!(open_timeout)
          @read_timeout = validate_timeout!(read_timeout)
          @write_timeout = validate_timeout!(write_timeout)
        end

        def get(url:, headers:)
          perform(:get, url, headers, nil)
        end

        def post_json(url:, headers:, body:)
          perform(:post, url, headers, body)
        end

        private

        # The transport promises finite timeouts; nil, non-numeric,
        # non-positive or infinite values would defeat that bound.
        def validate_timeout!(value)
          unless value.is_a?(Numeric) && value.real? && value.finite? && value > 0
            raise ArgumentError, "timeouts must be finite positive real Numerics"
          end
          value
        end

        def perform(method, url, headers, body)
          parsed = parse_allowed_url(url)
          return parsed unless parsed.ok?
          return Mapping.failure(Mapping::FAILURE_INVALID, "invalid_headers") unless headers.is_a?(Hash)

          load_features
          built = build_request(method, parsed.value, headers, body)
          return built unless built.ok?

          execute_request(parsed.value, built.value)
        end

        def load_features
          require "net/http"
          require "openssl"
        end

        def parse_allowed_url(url)
          require "uri"
          # Same encoding-safety rule as Pagination.next_link: view the URL
          # as UTF-8 before matching a UTF-8 regexp, so non-ASCII bytes
          # under a binary tag fail closed instead of raising. The view is
          # also what URI.parse and the prefix check consume — the original
          # string may carry a non-ASCII-compatible tag (UTF-16LE) whose
          # bytes are valid UTF-8, and running those operations on it would
          # raise Encoding::CompatibilityError outside the URI rescue.
          return Mapping.failure(Mapping::FAILURE_SOURCE, "invalid_url") unless url.is_a?(String)

          utf8 = url.dup.force_encoding(Encoding::UTF_8)
          unless utf8.valid_encoding? && !URL_FORBIDDEN.match?(utf8)
            return Mapping.failure(Mapping::FAILURE_SOURCE, "invalid_url")
          end

          uri =
            begin
              URI.parse(utf8)
            rescue URI::InvalidURIError
              return Mapping.failure(Mapping::FAILURE_SOURCE, "invalid_url")
            end
          unless uri.is_a?(URI::HTTPS) && uri.host == HOST && uri.port == 443 &&
                 uri.userinfo.nil? && uri.fragment.nil? && utf8.start_with?(API_BASE)
            return Mapping.failure(Mapping::FAILURE_SOURCE, "invalid_url")
          end

          Mapping.success(uri)
        end

        def build_request(method, uri, headers, body)
          request =
            case method
            when :get then Net::HTTP::Get.new(uri)
            when :post then Net::HTTP::Post.new(uri)
            else
              return Mapping.failure(Mapping::FAILURE_INVALID, "invalid_method")
            end

          headers.each do |key, value|
            key_utf8 = header_part_view(key)
            value_utf8 = header_part_view(value)
            if key_utf8.nil? || value_utf8.nil?
              return Mapping.failure(Mapping::FAILURE_INVALID, "invalid_headers")
            end

            # The request stores the normalized UTF-8 views: the original
            # strings may carry a non-ASCII-compatible tag that net/http's
            # own key lookup and serialization would meet later.
            request[key_utf8] = value_utf8
          end
          unless body.nil?
            return Mapping.failure(Mapping::FAILURE_INVALID, "invalid_body") unless body.is_a?(String)

            request.body = body
          end
          Mapping.success(request)
        end

        def header_part_view(value)
          return nil unless value.is_a?(String) && !value.empty?

          utf8 = value.dup.force_encoding(Encoding::UTF_8)
          utf8.valid_encoding? && !HEADER_FORBIDDEN.match?(utf8) ? utf8 : nil
        end

        def execute_request(uri, request)
          http = connect(uri)
          result = nil
          begin
            http.start do |conn|
              conn.request(request) do |res|
                status = res.code.to_i
                res_headers = {}
                res.each_header { |key, value| res_headers[key.downcase] = value }
                body = read_bounded_body(res)
                result = Mapping.success(
                  Response.new(status: status, headers: res_headers.freeze, body: body)
                )
              end
            end
          rescue ResponseTooLarge
            return Mapping.failure(Mapping::FAILURE_SOURCE, "response_too_large")
          rescue OpenSSL::SSL::SSLError
            return Mapping.failure(Mapping::FAILURE_SOURCE, "tls_error")
          rescue Timeout::Error, SocketError, SystemCallError, IOError, EOFError,
                 Net::HTTPBadResponse, Net::ProtocolError
            return Mapping.failure(Mapping::FAILURE_SOURCE, "transport_error")
          end
          result || Mapping.failure(Mapping::FAILURE_SOURCE, "transport_error")
        end

        def read_bounded_body(res)
          body = +""
          res.read_body do |chunk|
            if body.bytesize + chunk.bytesize > @max_response_bytes
              raise ResponseTooLarge
            end

            body << chunk
          end
          body.freeze
        end

        def connect(uri)
          http = Net::HTTP.new(uri.host, uri.port, nil)
          http.use_ssl = true
          http.verify_mode = OpenSSL::SSL::VERIFY_PEER
          http.open_timeout = @open_timeout
          http.read_timeout = @read_timeout
          http.write_timeout = @write_timeout if http.respond_to?(:write_timeout=)
          http.max_retries = 0 if http.respond_to?(:max_retries=)
          http
        end
      end
    end
  end
end
