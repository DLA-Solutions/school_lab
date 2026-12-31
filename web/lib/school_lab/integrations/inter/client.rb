# frozen_string_literal: true

require "base64"
require "uri"

module SchoolLab
  module Integrations
    module Inter
      class Client
        # Inter's OAuth scopes for the cobrança (boleto/Pix) resource. Unlike Cora, the token
        # request is scoped explicitly — a token minted without these scopes is accepted by the
        # token endpoint but rejected by the cobrança endpoints with 403.
        SCOPE = "boleto-cobranca.read boleto-cobranca.write"

        COBRANCAS_PATH = "/cobranca/v3/cobrancas"
        PDF_MAGIC = "%PDF"

        # Upper bound on the provider error body kept on a raised error (parsed or raw).
        MAX_ERROR_BODY_BYTES = 16_384

        def initialize(client_id:, client_secret:, certificate_pem:, private_key_pem:, token_cache:,
                       billing_urls: Configuration.current)
          @client_id = client_id
          @client_secret = client_secret
          @certificate_pem = certificate_pem
          @private_key_pem = private_key_pem
          @token_cache = token_cache
          @billing_urls = billing_urls
        end

        def get(path)
          request(:get, path)
        end

        def post(path, body: nil, content_type: "application/json")
          request(:post, path, body: body, content_type: content_type)
        end

        def delete(path)
          request(:delete, path)
        end

        # `GET /cobranca/v3/cobrancas/{codigoSolicitacao}/pdf` (needs `boleto-cobranca.read`, already
        # in SCOPE). Returns the boleto PDF as a binary String.
        #
        # The documented shape is a JSON object carrying the PDF as base64 under `pdf`
        # (cross-checked against an independent reverse-engineered client only — the official
        # developers.inter.co reference renders client-side; see docs/open-questions.md). The raw
        # PDF body is accepted too, so a provider-side change to a plain `application/pdf`
        # response does not break the guardian preview. Anything else, or bytes that are not a PDF,
        # raise UnexpectedResponseError rather than serve garbage to a guardian.
        def boleto_pdf(codigo_solicitacao)
          body = get("#{COBRANCAS_PATH}/#{ERB::Util.url_encode(codigo_solicitacao.to_s)}/pdf")
          decode_pdf(body)
        end

        private

        attr_reader :client_id, :client_secret, :certificate_pem, :private_key_pem, :token_cache, :billing_urls

        def request(method, path, body: nil, content_type: "application/json", retried: false)
          response = SchoolLab::Http.execute do
            authenticated_request(method, path, body: body, content_type: content_type)
          end

          if response.status == 401 && !retried
            token_cache.delete
            return request(method, path, body: body, content_type: content_type, retried: true)
          end

          map_response!(response)
        rescue SchoolLab::Http::ConnectionError => error
          raise connection_error(error)
        end

        def authenticated_request(method, path, body:, content_type:)
          token = access_token
          headers = { "Authorization" => "Bearer #{token}" }
          headers["Content-Type"] = content_type if body

          api_connection.run_request(method, path, body, headers)
        end

        def access_token
          token_cache.fetch { fetch_access_token }
        end

        def fetch_access_token
          SchoolLab::Http.execute do
            token_connection.post(token_path) do |request|
              request.headers["Content-Type"] = "application/x-www-form-urlencoded"
              request.body = URI.encode_www_form(
                grant_type: "client_credentials",
                client_id: client_id,
                client_secret: client_secret,
                scope: SCOPE
              )
            end
          end.then { |response| map_token_response!(response) }
        rescue SchoolLab::Http::ConnectionError => error
          raise connection_error(error)
        end

        # mTLS applies to the token request too — Inter authenticates the client certificate on
        # every call, including the one that mints the token.
        def api_connection
          @api_connection ||= build_connection(billing_urls.fetch(:api_base_url))
        end

        def token_connection
          @token_connection ||= build_connection(token_base_url)
        end

        def token_base_url
          uri = token_uri
          "#{uri.scheme}://#{uri.host}:#{uri.port}"
        end

        def token_path
          token_uri.request_uri
        end

        def token_uri
          @token_uri ||= URI(billing_urls.fetch(:token_url))
        end

        def build_connection(base_url)
          SchoolLab::Http.build_connection(
            base_url: base_url,
            certificate_pem: certificate_pem,
            private_key_pem: private_key_pem,
            open_timeout: Configuration::CONNECT_TIMEOUT,
            read_timeout: Configuration::READ_TIMEOUT
          )
        end

        def map_token_response!(response)
          case response.status
          when 200
            payload = JSON.parse(response.body)
            token = payload.fetch("access_token")
            expires_in = payload.fetch("expires_in", 86_400)
            token_cache.write(token, expires_in: Configuration.token_cache_ttl(expires_in))
          else
            map_response!(response)
          end
        rescue JSON::ParserError
          raise UnexpectedResponseError, "Invalid token response from provider"
        end

        def map_response!(response)
          code = response.status
          body = response.body.to_s

          case code
          when 200..299
            body
          when 400, 422
            raise ValidationError.new("Provider validation error", details: safe_error_body(body),
                                                                    **error_context(code, body))
          when 401, 403
            raise AuthenticationError.new("Provider authentication failed (#{code})", **error_context(code, body))
          when 429
            raise RateLimitError.new("Provider rate limit (429)", retry_after: retry_after_seconds(response),
                                                                  **error_context(code, body))
          when 500..599
            raise TransientError.new("Provider server error (#{code})", **error_context(code, body))
          else
            raise UnexpectedResponseError.new("Unexpected provider response (#{code})", **error_context(code, body))
          end
        end

        # Public message stays fixed; the root cause (TLS rejection, timeout, DNS...) rides along
        # as structured fields.
        def connection_error(error)
          TransientError.new("Provider connection error", cause_class: error.cause_class,
                                                          cause_message: error.cause_message)
        end

        # Only the delay-in-seconds form of the header; an HTTP date is ignored and the caller's
        # own backoff applies.
        def retry_after_seconds(response)
          Integer(response.headers["Retry-After"].to_s, 10, exception: false)
        end

        def error_context(code, body)
          { http_status: code, provider_response: provider_response_from(body) }
        end

        def decode_pdf(body)
          bytes = body.to_s.b
          return bytes if bytes.start_with?(PDF_MAGIC)

          encoded = JSON.parse(body).fetch("pdf").to_s.gsub(/\s+/, "")
          decoded = Base64.strict_decode64(encoded)
          return decoded if decoded.start_with?(PDF_MAGIC)

          raise UnexpectedResponseError, "Provider returned a boleto document that is not a PDF"
        rescue JSON::ParserError, KeyError, ArgumentError, TypeError
          raise UnexpectedResponseError, "Invalid boleto PDF response from provider"
        end

        # The provider body for diagnostics: parsed JSON when it parses, otherwise the raw string.
        # Oversized bodies are cut here so an error object never pins a huge payload; the
        # Billing serializer applies PII redaction and the final size cap before persistence.
        def provider_response_from(body)
          return nil if body.blank?
          return truncate_raw(body) if body.bytesize > MAX_ERROR_BODY_BYTES

          JSON.parse(body)
        rescue JSON::ParserError
          truncate_raw(body)
        end

        def truncate_raw(body)
          text = body.dup.force_encoding(Encoding::UTF_8).scrub("?")
          text.byteslice(0, MAX_ERROR_BODY_BYTES).scrub("")
        end

        def safe_error_body(body)
          JSON.parse(body)
        rescue JSON::ParserError
          { "message" => "unparseable provider error" }
        end
      end
    end
  end
end
