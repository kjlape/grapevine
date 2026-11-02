# frozen_string_literal: true

module Grapevine
  # Pure connection-lifecycle state for the agent: connect/disconnect
  # transitions, bounded reconnect backoff, heartbeat expiry, outcome
  # counters and clean shutdown. Deterministic: clock and randomness are
  # injected so tests pin every decision.
  #
  # This class models TUNNEL connection state only. It never retries
  # webhook deliveries — a completed downstream outcome is recorded once
  # and never replayed; failed outcomes are counted and dropped.
  class Lifecycle
    DEFAULTS = {
      base_delay: 1.0,        # seconds before the first redial
      max_delay: 30.0,        # backoff ceiling
      factor: 2.0,            # exponential growth per consecutive failure
      jitter: 0.2,            # ±20% jitter fraction
      heartbeat_interval: 15.0 # tunnel considered dead after this long with no frame (Cable pings every ~3s)
    }.freeze

    STATES = %i[connecting connected disconnected stopped].freeze

    LastEvent = Struct.new(:hook, :id, :ok, :at, keyword_init: true)

    attr_reader :state, :generation, :started_at, :delivered, :failed, :last_event, :last_error

    def initialize(clock: Process.method(:clock_gettime), random: Random.method(:rand), **options)
      @clock = clock
      @random = random
      @options = DEFAULTS.merge(options)
      @lock = Mutex.new
      @started_at = now
      @state = :connecting
      @generation = 0
      @attempt = 0
      @delivered = 0
      @failed = 0
      @last_event = nil
      @last_error = nil
      @last_frame_at = @started_at
      @connected_at = nil
      @stopped = false
    end

    # --- transitions -------------------------------------------------------

    # Begin dialing a new connection. Returns the new connection generation:
    # all acknowledgements and outcome records scoped to an older generation
    # are ignored, so a late ack from an old socket can never affect a new
    # attempt.
    def dial!
      synchronize do
        raise ShutdownError, "agent is stopped" if @stopped

        @state = :connecting
        @generation += 1
        @last_frame_at = now
        @generation
      end
    end

    # The tunnel is ready: subscription confirmed on this generation.
    def connected!
      synchronize do
        return false if @stopped
        @state = :connected
        @connected_at = now
        @attempt = 0 # backoff resets after a successful connect
        true
      end
    end

    # The tunnel dropped (socket error/close or heartbeat expiry).
    def connection_lost!(reason)
      synchronize do
        return false if @stopped
        @attempt += 1
        @state = :disconnected
        @last_error = reason.to_s
        true
      end
    end

    # Ordered, clean shutdown: no further dials, no further records.
    def stop!
      synchronize do
        @stopped = true
        @state = :stopped
        true
      end
    end

    def stopped?
      synchronize { @stopped }
    end

    # --- reconnect timing --------------------------------------------------

    # Bounded exponential backoff with jitter for the delay before the next
    # redial. Zero when connected (no redial pending). Deterministic under
    # injected randomness.
    def next_retry_delay
      synchronize do
        return 0.0 unless @state == :disconnected
        base = @options[:base_delay] * (@options[:factor]**[@attempt - 1, 0].max)
        base = @options[:max_delay] if base > @options[:max_delay]
        j = @options[:jitter]
        [base * (1.0 + ((@random.call * 2) - 1) * j), @options[:max_delay]].min
      end
    end

    # --- heartbeat ---------------------------------------------------------

    # Any frame from the receiver (including Cable's own ping frames)
    # proves the tunnel is alive.
    def frame_received!
      synchronize { @last_frame_at = now }
    end

    # True when no frame has arrived within the heartbeat window on an
    # established connection. The receiver's framework ping interval is the
    # source of truth; the agent adds no extra heartbeat protocol.
    def heartbeat_expired?
      synchronize do
        @state == :connected &&
          (now - @last_frame_at) > @options[:heartbeat_interval]
      end
    end

    def seconds_since_last_frame
      synchronize { now - @last_frame_at }
    end

    # --- outcome accounting -------------------------------------------------

    # Record ONE completed downstream delivery outcome for the CURRENT
    # connection generation. Records from an older generation (late acks
    # racing a redial) are rejected. Never stores bodies, secrets or
    # provider identities — only bounded metadata.
    def record_delivery!(hook, id, ok, generation:)
      synchronize do
        return false if @stopped || generation != @generation
        ok ? @delivered += 1 : @failed += 1
        @last_event = LastEvent.new(hook: hook.to_s, id: id.to_s, ok: ok, at: now)
        true
      end
    end

    # Seconds since process start (uptime resets only on agent restart —
    # counters describe this process's lifetime, nothing historical).
    def uptime
      now - @started_at
    end

    # A bounded, immutable snapshot for the status socket. Contains no
    # payload, secret or destination information.
    def snapshot
      synchronize do
        {
          state: @state,
          generation: @generation,
          uptime_seconds: (now - @started_at).round(3),
          connected_seconds: @connected_at ? (now - @connected_at).round(3) : nil,
          delivered: @delivered,
          failed: @failed,
          last_event: @last_event&.to_h&.merge(at: @last_event&.at&.round(3)),
          last_error: @last_error,
          seconds_since_last_frame: (now - @last_frame_at).round(3),
          stopped: @stopped
        }
      end
    end

    class ShutdownError < StandardError; end

    private

    def now
      @clock.call(Process::CLOCK_MONOTONIC)
    end

    def synchronize
      @lock.synchronize { yield }
    end
  end
end
