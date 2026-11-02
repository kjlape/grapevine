# frozen_string_literal: true

require "json"
require "websocket-client-simple"

module Grapevine
  # The private agent: dials OUT to the receiver over one authenticated
  # Action Cable WebSocket connection, forwards request envelopes to the
  # configured local destination and returns correlated acknowledgements.
  # One hook per agent run in slice 01 (development launch inputs).
  class Agent
    CableFrame = Struct.new(:type, :identifier, :payload)

    attr_reader :last_error

    def initialize(receiver_url:, hook:, token:, destination:, timeout: Grapevine::Config.delivery_timeout, logger: Logger.new($stdout, level: :debug))
      @receiver_url = URI(receiver_url)
      @hook = hook
      @token = token
      @destination = destination
      @timeout = timeout
      @logger = logger
      @forwarder = Forwarder.new(destination, timeout: timeout)
      @identifier = {channel: "TunnelChannel", hook: hook}.to_json
    end

    # Blocks until the connection dies; returns true when the tunnel ran
    # and was closed by the server, false on connection/subscription failure.
    # Entry point for frames from the read thread (see run: called with
    # an explicit agent receiver because of the gem's instance_exec).
    def handle_frame(client, event, flags, flags_lock)
      frame = decode(event.data)
      return unless frame

      case frame.type
      when "confirm_subscription"
        flags_lock.synchronize { flags[:confirmed] = true }
      when "reject_subscription"
        @last_error = "receiver rejected subscription for hook #{@hook}"
        flags_lock.synchronize { flags[:dead] = true }
      when "request"
        handle_request(client, frame.payload)
      end
    end

    def note_error(error, flags, flags_lock) # rubocop:disable Lint/UselessAccessModifier
      @last_error = "#{error.class}: #{error.respond_to?(:message) ? error.message : error.inspect}"
      flags_lock.synchronize { flags[:dead] = true }
    end

    def run
      ws_url = build_ws_url
      flags = {open: false, confirmed: false}
      flags_lock = Mutex.new
      agent = self
      origin = "#{@receiver_url.scheme}://#{@receiver_url.host}#{":#{@receiver_url.port}" if @receiver_url.port}"

      # Handlers MUST be registered inside the connect block: the client's
      # read thread starts immediately and emits :open as soon as the
      # handshake lands, so late registration loses the race.
      #
      # The gem instance_exec's handlers against the CLIENT object, so
      # everything here goes through the captured `agent` reference.
      ws = WebSocket::Client::Simple.connect(ws_url, headers: {"Origin" => origin}) do |client|
        client.on(:open) { flags_lock.synchronize { flags[:open] = true } }
        client.on(:error) { |error| agent.note_error(error, flags, flags_lock) }
        client.on(:close) { flags_lock.synchronize { flags[:dead] = true } }
        client.on(:message) { |event| agent.handle_frame(client, event, flags, flags_lock) }
      end

      wait_until = lambda do |key, seconds|
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          return true if flags_lock.synchronize { flags[key] }
          sleep 0.05
        end
        false
      end

      raise "receiver connection failed: #{@last_error}" unless wait_until.call(:open, 10)
      @logger.debug "tunnel open; subscribing #{@identifier}"
      ws.send({command: "subscribe", identifier: @identifier}.to_json)
      unless wait_until.call(:confirmed, 10)
        raise @last_error || "receiver rejected subscription or timed out"
      end

      @logger.info "grapevine agent: tunnel attached (hook=#{@hook})"
      sleep # keep the process attached; the socket thread owns the loop
      true
    end

    private

    def handle_request(ws, envelope)
      Thread.new do
        result = @forwarder.deliver(envelope)
        @logger.debug "ack >> id=#{envelope["id"]} ok=#{result.ok}"
        if result.ok
          response = Protocol.build_response(
            id: envelope["id"], status: result.status,
            headers: result.headers, body: result.body
          )
          ws.send({
            command: "message", identifier: @identifier,
            data: {action: "response", envelope: response}.to_json
          }.to_json)
        else
          # Never fabricate an HTTP status: an unreachable destination is
          # reported as delivery failure; the receiver answers the provider 504.
          ws.send({
            command: "message", identifier: @identifier,
            data: {action: "delivery_failed", id: envelope["id"]}.to_json
          }.to_json)
        end
      rescue Protocol::InvalidEnvelope => e
        @logger.warn "grapevine agent: bad envelope #{e.message}"
      rescue => e
        @logger.warn "grapevine agent: forward thread failed: #{e.class}: #{e.message}"
      end
    end

    def decode(raw)
      frame = JSON.parse(raw)
      identifier = frame["identifier"]
      payload = frame["message"] || (identifier ? safe_parse(identifier) : nil)
      # Cable message frames carry no top-level type; the delivered
      # envelope itself (payload) does.
      type = frame["type"] || (payload.is_a?(Hash) ? payload["type"] : nil)
      CableFrame.new(type: type, identifier: identifier, payload: payload)
    rescue JSON::ParserError
      nil
    end

    def safe_parse(json)
      JSON.parse(json)
    rescue JSON::ParserError
      nil
    end

    def pop_with_timeout(queue, seconds)
      queue.pop(timeout: seconds) == true
    rescue ThreadError
      false
    end

    def build_ws_url
      scheme = (@receiver_url.scheme == "https") ? "wss" : "ws"
      uri = @receiver_url.dup
      uri.scheme = scheme
      uri.path = uri.path.chomp("/") + "/cable"
      params = {token: @token, hook: @hook}
      uri.query = URI.encode_www_form(params)
      uri.to_s
    end
  end
end
