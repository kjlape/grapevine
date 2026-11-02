# frozen_string_literal: true

require "json"
require "logger"
require "websocket-client-simple"
require_relative "forwarder"
require_relative "lifecycle"
require_relative "protocol"
require_relative "status"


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

    attr_reader :last_error, :lifecycle

    def initialize(receiver_url:, token:, hooks:, timeout: Grapevine::ReceiverConfig.delivery_timeout, logger: Logger.new($stdout, level: :info), lifecycle: nil, status_path: Status.socket_path)
      @receiver_url = URI(receiver_url)
      @token = token
      # hooks: { "name" => destination_url_string } — fixed at startup.
      @hooks = hooks
      @timeout = timeout
      @logger = logger
      @forwarders = hooks.to_h { |name, dest| [name, Forwarder.new(dest, timeout: timeout)] }
      @identifiers = hooks.keys.to_h { |name| [name, {channel: "TunnelChannel", hook: name}.to_json] }
      @lifecycle = lifecycle || Lifecycle.new
      @status_path = status_path
      @stop_requested = false
    end

    # Keep the tunnel attached until stopped: dial, resubscribe every hook,
    # then monitor. On loss — socket death or heartbeat expiry — the pending
    # state is cleaned up (never replayed) and the tunnel redials with
    # bounded backoff. Returns true when the loop ends cleanly.
    def run
      start_status_server
      loop do
        break if stopped?
        run_connection
        next if stopped?
        sleep_backoff
      end
      true
    ensure
      # Normal (non-trap) context: the only place mutex and socket
      # teardown may run after a signal.
      @lifecycle.stop!
      stop_status_server
    end

    # Trap-context safe: an ivar write only. Ruby forbids locking a Mutex
    # inside a signal handler (ThreadError: can't be called from trap
    # context), so signal handlers must never call request_stop, which
    # touches the lifecycle mutex. The run loop polls this flag in normal
    # context and performs all mutex and socket work itself.
    def signal_stop
      @stop_requested = true
    end

    # Programmatic (non-trap) ordered shutdown: sets the stop flag and
    # marks the lifecycle stopped. The run loop's ensure block still owns
    # socket and status-server cleanup.
    def request_stop
      signal_stop
      @lifecycle.stop!
    end

    def stopped?
      @stop_requested || @lifecycle.stopped?
    end

    # Pair: authenticate and prove every configured hook can attach on
    # the receiver, then disconnect. Raises PairError with an actionable
    # message that never contains secrets. Pairing never creates
    # accounts and never mutates receiver routes.
    def pair!
      dial!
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
      when "ping"
        # Framework heartbeat: any frame from the receiver proves the
        # tunnel is alive; the agent adds no extra heartbeat protocol.
        @lifecycle.frame_received!
      when "confirm_subscription"
        @lifecycle.frame_received!
        flags_lock.synchronize { confirmed[hook] = true } if hook
      when "reject_subscription"
        @lifecycle.frame_received!
        @last_error = "receiver rejected subscription for hook #{hook || "unknown"} " \
                      "(unprovisioned hook, wrong secret, or hook already attached by another agent)"
        flags_lock.synchronize { flags[:dead] = true }
      when "request"
        @lifecycle.frame_received!
        handle_request(client, frame.payload)
      else
        # Cable control frames (welcome, ping-as-payload, etc.) refresh
        # the heartbeat window only.
        @lifecycle.frame_received!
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
      begin
        @ws = WebSocket::Client::Simple.connect(ws_url, headers: {"Origin" => origin}) do |client|
          client.on(:open) { flags_lock.synchronize { flags[:open] = true } }
          client.on(:error) { |error| agent.note_error(error, flags, flags_lock) }
          client.on(:close) { flags_lock.synchronize { flags[:dead] = true } }
          client.on(:message) { |event| agent.handle_frame(client, event, flags, confirmed, flags_lock) }
        end
      rescue StandardError => e
        # A refused/reset dial (e.g. receiver down at startup) is a
        # disconnect, not a crash: it must enter the bounded-redial
        # path like any other connection loss.
        raise ConnectionFailed.new("#{e.class}: #{e.message}")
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

        # Ready only now: the tunnel counts as connected after every hook's
        # subscription is confirmed, never on a bare socket open.
        @lifecycle.connected!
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

    # Connection-generation runtime. (Frames from the gem's read thread are
    # dispatched to the explicit agent receiver because of its
    # instance_exec.)

    # One attach/monitor cycle: dial a new generation, attach, then hold
    # until the tunnel dies (error/close/heartbeat expiry) or shutdown.
    def run_connection
      dial!
      attach!
      @logger.info "grapevine agent: tunnel attached (hooks=#{@hooks.keys.join(",")} generation=#{@lifecycle.generation})"
      monitor_connection
    rescue ConnectionFailed, PairError => e
      note_disconnect(e.message)
    end

    # Main-thread poll: heartbeat expiry on an established connection and
    # clean shutdown. The gem's read thread owns socket reads.
    def monitor_connection
      generation = @lifecycle.generation
      until stopped?
        sleep 0.2
        if @lifecycle.heartbeat_expired?
          note_disconnect("heartbeat expired (#{Lifecycle::DEFAULTS[:heartbeat_interval].to_i}s without a receiver frame)")
          close!
          return
        end
        if @lifecycle.state == :disconnected || generation != @lifecycle.generation
          note_disconnect("connection replaced")
          close!
          return
        end
      end
      note_disconnect("shutdown requested")
      close!
    end

    def note_disconnect(reason)
      @last_error = reason
      @lifecycle.connection_lost!(reason)
      @logger.warn "grapevine agent: tunnel disconnected (#{reason})"
    end

    # Bounded, jittered backoff between redials; responsive to shutdown.
    def sleep_backoff
      delay = @lifecycle.next_retry_delay
      return if delay <= 0
      @logger.info "grapevine agent: redialing in #{delay.round(1)}s"
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + delay
      while !stopped? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        sleep 0.1
      end
    end

    def dial!
      @lifecycle.dial!
    rescue Lifecycle::ShutdownError
      raise StopIteration
    end

    def start_status_server
      return if @status_path == "off"
      @status_server = Status::Server.new(lifecycle: @lifecycle, path: @status_path, logger: @logger).start
      @logger.info "grapevine agent: status socket #{@status_path}"
    rescue Status::InUseError, Status::UnsafePathError => e
      # Another live agent owns the socket, or the configured path holds
      # something this agent must never remove (regular file, symlink);
      # the tunnel still runs, but the operator must know status is not
      # observable from this process.
      @logger.warn "grapevine agent: status unavailable: #{e.message}"
    end

    def stop_status_server
      @status_server&.stop
    end

    private

    class ConnectionFailed < PairError
      def initialize(last_error)
        super("receiver connection failed: #{last_error || "handshake did not complete"}")
      end
    end

    def handle_request(ws, envelope)
      # Generation isolation: an acknowledgement may only travel on the
      # connection generation that received the request. A redial
      # invalidates it, so a late ack from an old socket is dropped.
      generation = @lifecycle.generation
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
        @lifecycle.record_delivery!(hook, envelope["id"], result.ok, generation: generation)
        next if generation != @lifecycle.generation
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
