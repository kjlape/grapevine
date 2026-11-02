# frozen_string_literal: true

require "monitor"

module Grapevine
  # Receiver coordination shell: one active agent attachment per hook,
  # bounded in-flight attempts, correlated completion in a single process.
  #
  # Acknowledgement processing is independent of waiting ingress threads:
  # deliverers block on a per-attempt Queue; the Action Cable worker pool
  # (separate threads) completes attempts via .complete.
  module Receiver
    Outcome = Struct.new(:status, :response)

    class << self
      def __setup__
        @__state__ ||= State.new
      end
      private :__setup__

      def state
        __setup__
      end

      # Attach a connection to a hook. One active agent per hook; the same
      # connection may hold several hooks. Returns true on success.
      def attach(hook, connection)
        state.synchronize do
          current = state.attachments[hook]
          return false if current && current != connection && current.alive?
          state.attachments[hook] = connection
          true
        end
      end

      # Remove every hook held by this connection and fail its pending
      # attempts. A dead stale connection loses its seat to a live one.
      def detach(connection)
        failed = []
        state.synchronize do
          state.attachments.delete_if { |_hook, conn| conn == connection }
          state.attempts.each do |id, attempt|
            next unless attempt.connection == connection
            attempt.complete(status: :failed, response: nil)
            failed << id
          end
        end
        failed.each { |id| state.attempts.delete(id) }
      end

      def attachment(hook)
        state.synchronize { state.attachments[hook] }
      end

      # Block until the correlated acknowledgement, an error condition, or
      # the deadline. Never queues behind a saturated receiver.
      def deliver(hook, envelope, timeout:, max_inflight:)
        id = envelope["id"]
        attempt = nil
        state.synchronize do
          connection = state.attachments[hook]
          return Outcome.new(status: :no_agent) unless connection&.alive?
          return Outcome.new(status: :saturated) if state.attempts.size >= max_inflight

          attempt = Attempt.new(id: id, hook: hook, connection: connection)
          state.attempts[id] = attempt
        end

        begin
          transmit = attempt.connection.transmit_request(envelope)
          unless transmit
            state.attempts.delete(id)
            return Outcome.new(status: :failed)
          end

          status, response = attempt.wait(deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout)
          Outcome.new(status: status, response: response)
        ensure
          state.attempts.delete(id)
        end
      end

      # Called from a Cable worker thread when the agent acknowledges.
      # Only the connection that owns the attempt may complete it.
      def complete(id, payload, connection:)
        attempt = state.synchronize { state.attempts[id] }
        return :unknown_attempt unless attempt
        return :stale_connection unless attempt.connection == connection

        begin
          response = Protocol.parse_response(payload)
        rescue Protocol::InvalidEnvelope
          attempt.complete(status: :failed, response: nil)
          return :invalid_response
        end

        attempt.complete(status: :ok, response: response)
        :completed
      end

      # Mark an attempt as failed when the agent could not deliver at all.
      # Only the owning connection may fail its own attempt.
      def fail_attempt(id, connection:)
        attempt = state.synchronize { state.attempts[id] }
        return :unknown_attempt unless attempt
        return :stale_connection unless attempt.connection == connection

        attempt.complete(status: :failed, response: nil)
        :failed
      end

      def inflight_count
        state.synchronize { state.attempts.size }
      end
    end

    class Attempt
      attr_reader :id, :hook, :connection

      def initialize(id:, hook:, connection:)
        @id = id
        @hook = hook
        @connection = connection
        @done = false
        @result = nil
        @lock = Monitor.new
        @signalled = @lock.new_cond
      end

      # Thread-safe; callable from any Cable worker thread.
      def complete(status:, response:)
        @lock.synchronize do
          return if @done
          @done = true
          @result = [status, response]
          @signalled.signal
        end
      end

      def wait(deadline:)
        @lock.synchronize do
          until @done
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            return [:timeout, nil] if remaining <= 0
            @signalled.wait(remaining)
          end
          @result
        end
      end
    end

    class State
      attr_accessor :attachments, :attempts

      def initialize
        @attachments = {}
        @attempts = {}
        @monitor = Monitor.new
      end

      def synchronize
        @monitor.synchronize { yield }
      end
    end
  end
end
