# frozen_string_literal: true

require "json"
require "base64"
require "securerandom"

module Grapevine
  # Functional core: opaque request/response envelopes for the tunnel.
  #
  # Envelopes are plain JSON-safe hashes. Payload bytes are carried as
  # base64 ("body_b64") so binary bodies survive JSON transport without
  # interpretation. Nothing here parses or inspects payload content.
  module Protocol
    HOP_BY_HOP_HEADERS = %w[
      connection keep-alive proxy-authenticate proxy-authorization
      te trailer transfer-encoding upgrade
    ].freeze

    # Headers the receiver never forwards to the destination because the
    # destination's own HTTP stack must own them.
    STRIPPED_REQUEST_HEADERS = (HOP_BY_HOP_HEADERS + %w[host content-length]).freeze

    # Headers the destination response never carries back verbatim.
    STRIPPED_RESPONSE_HEADERS = (HOP_BY_HOP_HEADERS + %w[content-length]).freeze

    MAX_ID_BYTES = 128

    class InvalidEnvelope < StandardError; end

    module_function

    def encode_bytes(binary)
      Base64.strict_encode64(binary.to_s)
    end

    def decode_bytes(b64)
      raise InvalidEnvelope, "body_b64 missing" unless b64.is_a?(String)
      Base64.strict_decode64(b64)
    rescue ArgumentError
      raise InvalidEnvelope, "body_b64 is not valid base64"
    end

    def header_map(headers_hash, strip:)
      headers_hash.each_with_object({}) do |(name, value), out|
        canonical = name.to_s.split("-").map(&:capitalize).join("-")
        next if canonical.empty?
        next if strip.any? { |banned| canonical.downcase == banned }
        # Rack joins repeated header values with ", " — document as a
        # known lossy framing exception; value is preserved verbatim.
        out[canonical] = value.is_a?(Array) ? value.join(", ") : value.to_s
      end
    end

    # Build a request envelope from explicit parts (pure; no Rack here).
    def build_request(id:, hook:, method:, full_path:, headers:, body:, max_body_bytes:)
      raise InvalidEnvelope, "id too long" if id.to_s.bytesize > MAX_ID_BYTES
      raise InvalidEnvelope, "hook missing" if hook.to_s.empty?
      raise InvalidEnvelope, "invalid method" unless /\A[A-Z]+\z/.match?(method.to_s)
      raise InvalidEnvelope, "body exceeds limit" if body.bytesize > max_body_bytes

      {
        "type" => "request",
        "id" => id.to_s,
        "hook" => hook.to_s,
        "method" => method.to_s,
        "path" => full_path.to_s,
        "headers" => header_map(headers, strip: STRIPPED_REQUEST_HEADERS),
        "body_b64" => encode_bytes(body)
      }
    end

    # Build a request envelope straight from a Rack env without triggering
    # parameter parsing; verbatim bytes come from the RawBodyBuffer capture.
    def request_from_rack(env, hook:, max_body_bytes:, id: SecureRandom.uuid)
      # Grapevine::RawBodyBuffer captured the verbatim bytes before any
      # middleware could consume rack.input; envelope carries a String.
      body = (env["grapevine.raw_body"] || +"".b).b
      if body.bytesize > max_body_bytes
        raise InvalidEnvelope, "body exceeds limit"
      end

      env_headers = env.each_with_object({}) do |(key, value), out|
        next unless key.is_a?(String) && key.start_with?("HTTP_")
        out[key.delete_prefix("HTTP_").tr("_", "-").downcase] = value
      end
      # content-type lives outside HTTP_* in Rack.
      env_headers["content-type"] = env["CONTENT_TYPE"] if env["CONTENT_TYPE"]

      query = env["QUERY_STRING"].to_s
      full_path = query.empty? ? env["PATH_INFO"].to_s : "#{env["PATH_INFO"]}?#{query}"

      build_request(
        id: id, hook: hook, method: env["REQUEST_METHOD"],
        full_path: full_path,
        headers: env_headers, body: body, max_body_bytes: max_body_bytes
      )
    end

    # Parse + validate a response envelope from the agent. Returns a hash
    # with symbol keys; never treats transport success as delivery success.
    def parse_response(payload)
      raise InvalidEnvelope, "response is not an object" unless payload.is_a?(Hash)
      id = payload["id"]
      status = payload["status"]
      raise InvalidEnvelope, "id missing" unless id.is_a?(String) && !id.empty?
      raise InvalidEnvelope, "status missing" unless status.is_a?(Integer) && status.between?(200, 599)

      body = payload.key?("body_b64") ? decode_bytes(payload["body_b64"]) : ""
      headers = payload["headers"].to_h { |k, v| [k.to_s, v.to_s] }
      headers = header_map(headers, strip: STRIPPED_RESPONSE_HEADERS)

      {id: id, status: status, headers: headers, body: body}
    end

    def build_response(id:, status:, headers:, body:)
      {
        "type" => "response",
        "id" => id,
        "status" => status,
        "headers" => header_map(headers, strip: STRIPPED_RESPONSE_HEADERS),
        "body_b64" => encode_bytes(body)
      }
    end
  end
end
