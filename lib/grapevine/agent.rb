# frozen_string_literal: true

require "json"
require "websocket-client-simple"

module Grapevine
  # The private agent: dials OUT to the receiver over one authenticated
  # Action Cable WebSocket connection, subscribes every configured hook
  # on that single connection, forwards request envelopes to each hook's
  # configured local destination and returns correlated acknowledgements.
  # Destinations come exclusively from the local config; nothing received
  # over the wire can change them. No retries, no redirects, no payload
  # logging, no payload files.
  class Agent
    CableFrame = Struct.new(:type, :identifier, :payload, keyword_init: true)

    class PairError < StandardError; end

    attr_reader :last_error

    def initialize(receiver_url:, token:, hooks:, timeout: Grapevine::ReceiverConfig.delivery_timeout, logger: Logger.new($stdout, level: :info))
      @receiver_url = URI(receiver_url)
      @token = token
      # hooks: { "name" => destination_url_string } — fixed at startup.
      @hooks = hooks
      @timeout = timeout
      @logger = logger
      @forwarders = hooks.to_h { |name, dest| [name, Forwarder.new(dest, timeout: timeout)] }
      @identifiers = hooks.keys.to_h { |name| [name, {channel: "TunnelChannel", hook: name}.to_json] }
    end

    # Attach all configured hooks on one connection and keep running
    # until killed. Returns true when the tunnel ran.
    def run
      attach!
      @logger.info "grapevine agent: tunnel attached (hooks=#{@hooks.keys.join(",")})"
      sleep # keep the process attached; the socket thread owns the loop
      true
    end

    # Pair: authenticate and prove every configured hook can attach on
    # the receiver, then disconnect. Raises PairError with an actionable
    # message that never contains secrets. Pairing never creates
    # accounts and never mutates receiver routes.
    def pair!
      attach!
      @logger.info "grapevine agent: paired successfully"
      close!
      true
    end

    def note_error(error, flags, flags_lock)
      @last_error = "#{error.class}: #{error.respond_to?(:message) ? error.message : error.inspect}"
      flags_lock.synchronize { flags[:dead] = true }
    end

    def handle_frame(client, event, flags, confirmed, flags_lock)
      frame = decode(event.data)
      return unless frame

      hook = identifier_hook(frame.identifier)
      case frame.type
      when "confirm_subscription"
        flags_lock.synchronize { confirmed[hook] = true } if hook
      when "reject_subscription"
        @last_error = "receiver rejected subscription for hook #{hook || "unknown"} " \
                      "(unprovisioned hook, wrong secret, or hook already attached by another agent)"
        flags_lock.synchronize { flags[:dead] = true }
      when "request"
        handle_request(client, frame.payload)
      end
    end


    # Connect, subscribe every hook, wait until all confirmations land.
    def attach!
      ws_url = build_ws_url
      flags = {open: false, closed: false}
      confirmed = {}
      flags_lock = Mutex.new
      agent = self
      origin = "#{@receiver_url.scheme}://#{@receiver_url.host}#{":#{@receiver_url.port}" if @receiver_url.port}"

      # Handlers MUST be registered inside the connect block: the client's
      # read thread starts immediately and emits :open as soon as the
      # handshake lands, so late registration loses the race. The gem
      # instance_exec's handlers against the CLIENT object, so everything
      # here goes through the captured `agent` reference.
      @ws = WebSocket::Client::Simple.connect(ws_url, headers: {"Origin" => origin}) do |client|
        client.on(:open) { flags_lock.synchronize { flags[:open] = true } }
        client.on(:error) { |error| agent.note_error(error, flags, flags_lock) }
        client.on(:close) { flags_lock.synchronize { flags[:dead] = true } }
        client.on(:message) { |event| agent.handle_frame(client, event, flags, confirmed, flags_lock) }
      end

      wait_until = lambda do |condition, seconds, what|
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          return true if flags_lock.synchronize { condition.call }
          sleep 0.05
        end
        raise PairError, "timed out waiting for #{what}"
      end

      begin
        raise ConnectionFailed.new(@last_error) unless wait_until.call(-> { flags[:open] }, 10, "receiver connection")

        @hooks.each_key do |name|
          @logger.debug "tunnel open; subscribing #{name}"
          @ws.send({command: "subscribe", identifier: @identifiers[name]}.to_json)
        end
        wait_until.call(-> { confirmed.size >= @hooks.size }, 10, "hook subscription confirmations")
      rescue ConnectionFailed, PairError
        close!
        raise
      end
      true
    end

    def close!
      @ws&.close if @ws.respond_to?(:close) && !@ws.closed?
    rescue StandardError
      nil
    end

    # Entry point for frames from the read thread (called with an explicit
    # agent receiver because of the gem's instance_exec).
    private

    class ConnectionFailed < PairError
      def initialize(last_error)
        super("receiver connection failed: #{last_error || "handshake did not complete"}")
      end
    end

    def handle_request(ws, envelope)
      Thread.new do
        hook = envelope["hook"]
        forwarder = @forwarders[hook]
        unless forwarder
          # Cannot happen for subscribed hooks; a receiver cannot invent
          # new routes, and an unknown hook is dropped without delivery.
          @logger.warn "grapevine agent: no configured destination for hook #{hook}; dropping"
          next
        end

        result = forwarder.deliver(envelope)
        @logger.debug "ack >> hook=#{hook} id=#{envelope["id"]} ok=#{result.ok}"
        if result.ok
          response = Protocol.build_response(
            id: envelope["id"], status: result.status,
            headers: result.headers, body: result.body
          )
          ws.send({
            command: "message", identifier: @identifiers[hook],
            data: {action: "response", envelope: response}.to_json
          }.to_json)
        else
          # Never fabricate an HTTP status: an unreachable destination is
          # reported as delivery failure; the receiver answers 504.
          ws.send({
            command: "message", identifier: @identifiers[hook],
            data: {action: "delivery_failed", id: envelope["id"]}.to_json
          }.to_json)
        end
      rescue Protocol::InvalidEnvelope => e
        @logger.warn "grapevine agent: bad envelope #{e.message}"
      rescue StandardError => e
        @logger.warn "grapevine agent: forward thread failed: #{e.class}: #{e.message}"
      end
    end

    def identifier_hook(identifier)
      parsed = identifier && (JSON.parse(identifier) rescue nil)
      parsed.is_a?(Hash) ? parsed["hook"] : nil
    rescue JSON::ParserError
      nil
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

    def build_ws_url
      scheme = @receiver_url.scheme == "https" ? "wss" : "ws"
      uri = @receiver_url.dup
      uri.scheme = scheme
      uri.path = uri.path.chomp("/") + "/cable"
      uri.query = URI.encode_www_form({token: @token, hooks: @hooks.keys.join(",")})
      uri.to_s
    end
  end
end
