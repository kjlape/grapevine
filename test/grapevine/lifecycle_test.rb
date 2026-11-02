# frozen_string_literal: true

require "test_helper"

module Grapevine
  # Deterministic lifecycle decisions: injected clock and randomness pin
  # every transition, backoff bound, heartbeat expiry and counter move.
  class LifecycleTest < ActiveSupport::TestCase
    T0 = 1_000.0

    def setup
      @t = T0
      # Deterministic "randomness": always 0.5 (no jitter offset).
      @life = Lifecycle.new(
        clock: ->(_) { @t },
        random: -> { 0.5 }
      )
    end

    def advance(seconds)
      @t += seconds
    end

    test "starts connecting at generation 0 with zero counters and uptime anchored at process start" do
      assert_equal :connecting, @life.state
      assert_equal 0, @life.generation
      assert_equal 0, @life.delivered
      assert_equal 0, @life.failed
      assert_nil @life.last_event
      advance(5)
      assert_in_delta 5.0, @life.uptime, 0.001
    end

    test "dial! bumps the generation and invalidates records from older generations" do
      g1 = @life.dial!
      assert_equal 1, g1
      @life.connected!

      # Late ack from generation 1 after a redial must NOT count.
      g2 = @life.dial!
      assert_equal 2, g2
      refute @life.record_delivery!("gh", "id-1", true, generation: g1)
      assert_equal 0, @life.delivered

      assert @life.record_delivery!("gh", "id-2", true, generation: g2)
      assert_equal 1, @life.delivered
      assert_equal "gh", @life.last_event.hook
      assert_equal "id-2", @life.last_event.id
      assert @life.last_event.ok
    end

    test "connected! resets backoff attempts and marks connected" do
      @life.dial!
      @life.connection_lost!("boom")
      @life.connection_lost!("boom")
      assert_equal 2.0, @life.next_retry_delay # attempt 2 → base * 2^1, jitter 0
      @life.dial!
      @life.connected!
      assert_equal 0.0, @life.next_retry_delay # connected: no redial pending
      assert_equal :connected, @life.state
    end

    test "backoff grows exponentially, is bounded by max_delay and jittered deterministically" do
      life = Lifecycle.new(
        clock: ->(_) { @t },
        random: -> { 1.0 }, # +max jitter
        base_delay: 1.0, max_delay: 6.0, factor: 2.0, jitter: 0.5
      )
      delays = []
      6.times do
        life.dial!
        life.connection_lost!("boom")
        delays << life.next_retry_delay
      end
      # attempt 1..6 → base 1,2,4,8→cap 6,6,6 with +50% jitter: 1.5,3,6,9→6,6,6
      assert_in_delta 1.5, delays[0], 0.001
      assert_in_delta 3.0, delays[1], 0.001
      assert_in_delta 6.0, delays[2], 0.001
      assert_equal [6.0, 6.0, 6.0], delays[3..]
    end

    test "heartbeat expires only after the window on a connected tunnel and any frame refreshes it" do
      @life.dial!
      @life.connected!
      advance(10)
      refute @life.heartbeat_expired?
      advance(6)
      assert @life.heartbeat_expired? # 16s silence > the 15s window
    end

    test "heartbeat window is exactly the configured interval" do
      life = Lifecycle.new(clock: ->(_) { @t }, random: -> { 0.5 }, heartbeat_interval: 15.0)
      life.dial!
      life.connected!
      advance(14.9)
      refute life.heartbeat_expired?
      life.frame_received!
      advance(14.9)
      refute life.heartbeat_expired?
      advance(0.2)
      assert life.heartbeat_expired?
      assert_in_delta 15.1, life.seconds_since_last_frame, 0.001
    end

    test "heartbeat is never expired while disconnected or connecting" do
      advance(100)
      refute @life.heartbeat_expired? # still connecting
    end

    test "delivery counters count ok and failed outcomes since process start" do
      g = @life.dial!
      @life.connected!
      @life.record_delivery!("gh", "a", true, generation: g)
      @life.record_delivery!("gh", "b", false, generation: g)
      @life.record_delivery!("gh", "c", true, generation: g)
      assert_equal 2, @life.delivered
      assert_equal 1, @life.failed
      assert @life.last_event.ok # the LAST event is the most recent outcome
      assert_equal "c", @life.last_event.id
    end

    test "records after stop are rejected" do
      g = @life.dial!
      @life.stop!
      refute @life.record_delivery!("gh", "x", true, generation: g)
      assert_raises(Lifecycle::ShutdownError) { @life.dial! }
      assert_equal :stopped, @life.state
    end

    test "snapshot is bounded, JSON-safe and carries no payload or destination data" do
      g = @life.dial!
      @life.connected!
      @life.record_delivery!("gh", "abc", true, generation: g)
      advance(2)
      snap = @life.snapshot
      assert_equal %i[state generation uptime_seconds connected_seconds delivered failed
                      last_event last_error seconds_since_last_frame stopped], snap.keys
      assert_equal :connected, snap[:state]
      assert_equal %i[hook id ok at], snap[:last_event].keys
      assert_equal 1, snap[:delivered]
      assert_in_delta 2.0, snap[:connected_seconds], 0.01
      assert JSON.generate(snap) # JSON-safe
      refute snap.to_s.match?(/destination|token|http/)
    end

    test "connection_lost tracks the reason and increments the retry attempt" do
      @life.dial!
      @life.connection_lost!("socket closed")
      assert_equal :disconnected, @life.state
      assert_equal "socket closed", @life.last_error
      assert_operator @life.next_retry_delay, :>, 0
    end
  end
end
