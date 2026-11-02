# frozen_string_literal: true

require "net/http"
require "uri"

module Grapevine
  # Destination-side delivery for the agent: one HTTP call, no retries,
  # no redirects followed, responses returned verbatim (minus hop-by-hop
  # framing, which the agent's own HTTP stack re-derives).
  class Forwarder
    # Transport-level failures only; everything here means "the
    # destination was not reached or did not answer in time" and is
    # reported as a delivery failure — never a fabricated success.
    DELIVERY_ERRORS = [
      OpenSSL::SSL::SSLError, SocketError, IO::TimeoutError,
      Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EHOSTUNREACH,
      Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, SystemCallError
    ].freeze
    Result = Struct.new(:ok, :status, :headers, :body)

    def initialize(destination_url, timeout:)
      @uri = URI(destination_url)
      @timeout = timeout
    end

    # `envelope` is a Grapevine::Protocol request envelope. The
    # destination's configured path is used as-is; the original request's
    # query string is preserved verbatim. Never follows redirects.
    def deliver(envelope)
      uri = merge_uri(envelope["path"].to_s)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.open_timeout = @timeout
      http.read_timeout = @timeout
      http.write_timeout = @timeout if http.respond_to?(:write_timeout=)

      request = build_request(envelope, uri)
      response = http.request(request)

      headers = response.each_header.to_h
      body = response.body.to_s.force_encoding(Encoding::BINARY)
      Result.new(ok: true, status: response.code.to_i, headers: headers, body: body)
    rescue *DELIVERY_ERRORS
      Result.new(ok: false, status: nil, headers: nil, body: nil)
    end

    private

    def merge_uri(path_with_query)
      base = @uri.dup
      _path, _, query = path_with_query.partition("?")
      # The configured destination path is the endpoint; the original
      # query string rides along verbatim.
      base.query = query unless query.empty?
      base
    end

    def build_request(envelope, uri)
      klass = {
        "GET" => Net::HTTP::Get, "POST" => Net::HTTP::Post,
        "PUT" => Net::HTTP::Put, "PATCH" => Net::HTTP::Patch,
        "DELETE" => Net::HTTP::Delete, "HEAD" => Net::HTTP::Head,
        "OPTIONS" => Net::HTTP::Options
      }[envelope["method"]] || Net::HTTP::GenericRequest

      request = klass.new(uri.request_uri)
      envelope["headers"].each do |name, value|
        request[name] = value
      end
      request.body = Grapevine::Protocol.decode_bytes(envelope["body_b64"]) unless klass == Net::HTTP::Head
      request
    end
  end
end
