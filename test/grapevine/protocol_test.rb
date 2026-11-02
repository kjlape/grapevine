# frozen_string_literal: true

require "test_helper"

module Grapevine
  class ProtocolTest < ActiveSupport::TestCase
    BINARY = ["89504e470d0a1a0a0000000d49484452"].pack("H*") + "\x00\x01\x02".b
    LARGE_BODY_LIMIT = 64

    test "round trips binary bodies and signing headers losslessly" do
      envelope = Protocol.build_request(
        id: "abc-123", hook: "svc", method: "POST", full_path: "/hooks/svc?a=1&b=2",
        headers: {"X-Hub-Signature-256" => "sha256=deadbeef", "Content-Type" => "application/octet-stream"},
        body: BINARY, max_body_bytes: 1_000_000
      )

      json = JSON.parse(envelope.to_json) # must survive a JSON round trip
      assert_equal "request", json["type"]
      assert_equal "a=1&b=2", json["path"].split("?", 2)[1]
      parsed_body = Protocol.decode_bytes(json["body_b64"])
      assert_equal BINARY, parsed_body
      assert_equal Encoding::BINARY, parsed_body.encoding
      assert_equal "sha256=deadbeef", json["headers"]["X-Hub-Signature-256"]
    end

    test "envelope is valid JSON with base64 body, never parsed payload content" do
      payload = '{"weird":"json with {nested} stuff"}'
      envelope = Protocol.build_request(id: "x", hook: "h", method: "POST",
        full_path: "/hooks/h", headers: {}, body: payload, max_body_bytes: 1000)
      assert_nothing_raised { JSON.generate(envelope) }
      assert_equal payload, Protocol.decode_bytes(envelope["body_b64"])
    end

    test "strips hop-by-hop, host and content-length headers" do
      envelope = Protocol.build_request(id: "x", hook: "h", method: "POST",
        full_path: "/h",
        headers: {"Connection" => "keep-alive", "Transfer-Encoding" => "chunked",
                  "Host" => "grapevine.example.com", "Content-Length" => "5",
                  "X-Keep" => "yes"},
        body: "hello", max_body_bytes: 1000)
      assert_equal({"X-Keep" => "yes"}, envelope["headers"])
    end

    test "repeated header values are preserved verbatim as Rack joins them" do
      # Rack pre-joins repeated headers with ", " before we ever see them.
      envelope = Protocol.build_request(id: "x", hook: "h", method: "GET",
        full_path: "/h", headers: {"X-Double" => "one, two"}, body: "", max_body_bytes: 10)
      assert_equal "one, two", envelope["headers"]["X-Double"]
    end

    test "rejects oversized bodies before networking" do
      assert_raises(Protocol::InvalidEnvelope) do
        Protocol.build_request(id: "x", hook: "h", method: "POST", full_path: "/h",
          headers: {}, body: "x" * 65, max_body_bytes: LARGE_BODY_LIMIT)
      end
    end

    test "rejects invalid methods, hooks and ids" do
      assert_raises(Protocol::InvalidEnvelope) do
        Protocol.build_request(id: "x", hook: "h", method: "TRACE;DROP", full_path: "/h",
          headers: {}, body: "", max_body_bytes: 10)
      end
      assert_raises(Protocol::InvalidEnvelope) do
        Protocol.build_request(id: "x", hook: "", method: "POST", full_path: "/h",
          headers: {}, body: "", max_body_bytes: 10)
      end
      assert_raises(Protocol::InvalidEnvelope) do
        Protocol.build_request(id: "x" * 200, hook: "h", method: "POST", full_path: "/h",
          headers: {}, body: "", max_body_bytes: 10)
      end
    end

    test "request_from_rack uses the RawBodyBuffer capture, never param parsing" do
      env = {
        "REQUEST_METHOD" => "PUT", "PATH_INFO" => "/hooks/svc",
        "QUERY_STRING" => "sig=zz", "grapevine.raw_body" => "\xDE\xAD\xBE\xEF".b,
        "HTTP_X_SIGNATURE" => "hmac=aa", "CONTENT_TYPE" => "application/binary"
      }
      envelope = Protocol.request_from_rack(env, hook: "svc", max_body_bytes: 100)
      assert_equal "\xDE\xAD\xBE\xEF".b, Protocol.decode_bytes(envelope["body_b64"])
      assert_equal "PUT", envelope["method"]
      assert_equal "/hooks/svc?sig=zz", envelope["path"]
      assert_equal "hmac=aa", envelope["headers"]["X-Signature"]
      assert_equal "application/binary", envelope["headers"]["Content-Type"]
    end

    test "RawBodyBuffer captures bytes into memory before middleware can consume them" do
      captured = nil
      app = ->(env) {
        captured = env["grapevine.raw_body"]
        [200, {}, ["ok"]]
      }
      middleware = Grapevine::RawBodyBuffer.new(app)
      input = StringIO.new("\x00\x01raw".b)
      status, = middleware.call("REQUEST_METHOD" => "POST", "rack.input" => input)

      assert_equal 200, status
      assert_equal "\x00\x01raw".b, captured
      assert_equal "\x00\x01raw".b, input.rewind && input.read # original input rewound+intact
    end

    test "RawBodyBuffer passes GET/HEAD through untouched" do
      called = false
      app = ->(env) {
        called = true
        [200, {}, []]
      }
      middleware = Grapevine::RawBodyBuffer.new(app)
      middleware.call("REQUEST_METHOD" => "GET", "rack.input" => StringIO.new("x"))
      assert called
    end

    test "response parse validates shape and decodes body" do
      response = Protocol.build_response(id: "abc", status: 201,
        headers: {"Content-Type" => "text/plain", "Transfer-Encoding" => "chunked"}, body: "ok".b)
      parsed = Protocol.parse_response(response)
      assert_equal "abc", parsed[:id]
      assert_equal 201, parsed[:status]
      assert_equal "ok", parsed[:body]
      assert parsed[:headers].key?("Content-Type")
      refute parsed[:headers].key?("Transfer-Encoding")
    end

    test "response parse rejects invalid payloads" do
      assert_raises(Protocol::InvalidEnvelope) { Protocol.parse_response("nope") }
      assert_raises(Protocol::InvalidEnvelope) { Protocol.parse_response({"id" => "a"}) }
      assert_raises(Protocol::InvalidEnvelope) { Protocol.parse_response({"id" => "a", "status" => 99}) }
      assert_raises(Protocol::InvalidEnvelope) do
        Protocol.parse_response({"id" => "a", "status" => 200, "body_b64" => "!!!not-base64!!!"})
      end
    end

    test "empty body round trips as empty string" do
      response = Protocol.build_response(id: "a", status: 204, headers: {}, body: "")
      assert_equal "", Protocol.parse_response(response)[:body]
    end
  end
end
