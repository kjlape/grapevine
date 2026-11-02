# frozen_string_literal: true

require "test_helper"

module Grapevine
  # Registry behavior with fake agent links (no sockets): correlation,
  # saturation, liveness, stale connections.
  class BridgeTest < ActiveSupport::TestCase
    setup do
      Receiver.state.instance_variable_set(:@attachments, {})
      Receiver.state.instance_variable_set(:@attempts, {})
    end

    class FakeLink
      def initialize(connected: true)
        @connected = connected
        @transmissions = []
      end

      attr_reader :transmissions

      def alive? = @connected

      def transmit_request(envelope)
        @transmissions << envelope
        true
      end

      def disconnect = @connected = false
    end

    def envelope_for(hook: "svc", id: "id-1")
      Protocol.build_request(id: id, hook: hook, method: "POST", full_path: "/hooks/#{hook}",
        headers: {"X-A" => "b"}, body: "payload", max_body_bytes: 1000)
    end

    test "attach, deliver and correlated completion" do
      link = FakeLink.new
      assert Receiver.attach("svc", link)

      outcome = nil
      thread = Thread.new do
        outcome = Receiver.deliver("svc", envelope_for, timeout: 2, max_inflight: 5)
      end
      Thread.pass until Receiver.inflight_count == 1

      # A successful channel transmission is not a delivery: outcome still pending.
      assert_nil outcome

      payload = Protocol.build_response(id: "id-1", status: 200, headers: {"Content-Type" => "text/plain"}, body: "done")
      assert_equal :completed, Receiver.complete("id-1", payload, connection: link)
      thread.join

      assert_equal :ok, outcome.status
      assert_equal 200, outcome.response[:status]
      assert_equal "done", outcome.response[:body]
    end

    test "deliver with no attached agent is an immediate bounded failure" do
      outcome = Receiver.deliver("svc", envelope_for, timeout: 2, max_inflight: 5)
      assert_equal :no_agent, outcome.status
      assert_nil outcome.response
    end

    test "timeout yields bounded failure, never false success" do
      link = FakeLink.new
      Receiver.attach("svc", link)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      outcome = Receiver.deliver("svc", envelope_for(id: "t-1"), timeout: 0.2, max_inflight: 5)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_equal :timeout, outcome.status
      assert elapsed < 2
    end

    test "correlated responses complete only the matching attempt" do
      link = FakeLink.new
      Receiver.attach("svc", link)

      first = Thread.new { Receiver.deliver("svc", envelope_for(id: "a"), timeout: 2, max_inflight: 5) }
      Thread.pass until Receiver.inflight_count == 1
      second = Thread.new { Receiver.deliver("svc", envelope_for(id: "b"), timeout: 2, max_inflight: 5) }
      Thread.pass until Receiver.inflight_count == 2

      payload_b = Protocol.build_response(id: "b", status: 200, headers: {}, body: "B")
      payload_a = Protocol.build_response(id: "a", status: 404, headers: {}, body: "A")
      Receiver.complete("b", payload_b, connection: link)
      Receiver.complete("a", payload_a, connection: link)

      assert_equal 404, first.value.response[:status]
      assert_equal "A", first.value.response[:body]
      assert_equal "B", second.value.response[:body]
    end

    test "late responses cannot complete an attempt that already ended" do
      link = FakeLink.new
      Receiver.attach("svc", link)
      outcome = Receiver.deliver("svc", envelope_for(id: "gone"), timeout: 0.1, max_inflight: 5)
      assert_equal :timeout, outcome.status

      payload = Protocol.build_response(id: "gone", status: 200, headers: {}, body: "late")
      assert_equal :unknown_attempt, Receiver.complete("gone", payload, connection: link)
    end

    test "stale-connection responses cannot complete new attempts" do
      old_link = FakeLink.new
      Receiver.attach("svc", old_link)
      new_link = FakeLink.new

      # Live agent evicts a dead one.
      old_link.disconnect
      assert Receiver.attach("svc", new_link)
      assert_equal new_link, Receiver.attachment("svc")

      thread = Thread.new { Receiver.deliver("svc", envelope_for(id: "fresh"), timeout: 2, max_inflight: 5) }
      Thread.pass until Receiver.inflight_count == 1

      payload = Protocol.build_response(id: "fresh", status: 200, headers: {}, body: "spoof")
      assert_equal :stale_connection, Receiver.complete("fresh", payload, connection: old_link)
      assert_equal :completed, Receiver.complete("fresh", payload, connection: new_link)
      assert_equal :ok, thread.value.status
    end

    test "in-flight limit rejects predictably without queueing" do
      link = FakeLink.new
      Receiver.attach("svc", link)
      2.times { |i| Thread.new { Receiver.deliver("svc", envelope_for(id: "f#{i}"), timeout: 2, max_inflight: 2) } }
      Thread.pass until Receiver.inflight_count == 2

      outcome = Receiver.deliver("svc", envelope_for(id: "extra"), timeout: 1, max_inflight: 2)
      assert_equal :saturated, outcome.status
      assert_equal 2, Receiver.inflight_count # nothing queued

      Receiver.complete("f0", Protocol.build_response(id: "f0", status: 200, headers: {}, body: ""), connection: link)
    end

    test "detach fails pending attempts of the disconnecting agent" do
      link = FakeLink.new
      Receiver.attach("svc", link)
      thread = Thread.new { Receiver.deliver("svc", envelope_for(id: "will-drop"), timeout: 5, max_inflight: 5) }
      Thread.pass until Receiver.inflight_count == 1

      Receiver.detach(link)

      assert_equal :failed, thread.value.status
      assert_equal :no_agent, Receiver.deliver("svc", envelope_for(id: "after"), timeout: 0.05, max_inflight: 5).status
    end

    test "dead attachment is treated as no agent" do
      link = FakeLink.new
      link.disconnect
      Receiver.attach("svc", link)
      assert_equal :no_agent, Receiver.deliver("svc", envelope_for(id: "dead"), timeout: 0.05, max_inflight: 5).status
    end

    test "unknown hook names cannot be attached through the channel" do
      assert_not Grapevine::ReceiverConfig.allowed_hook?("not-allowed")
      assert_nil Receiver.attachment("not-allowed")
    end
  end

  class TunnelChannelTest < ActionCable::Channel::TestCase
    tests TunnelChannel
    setup do
      Grapevine::Receiver.state.instance_variable_set(:@attachments, {})
      Grapevine::Receiver.state.instance_variable_set(:@attempts, {})
      stub_connection(agent_token_ok: true)
      ENV["GRAPEVINE_HOOKS"] = "allowed-hook"
    end

    teardown do
      ENV.delete("GRAPEVINE_HOOKS")
    end

    test "subscription is rejected for a hook outside the static allowlist" do
      # Rejection leaves no subscription object behind.
      assert_nil subscription
    end

    test "subscription for an allowed hook attaches to the registry and transmits directly" do
      subscribe hook: "allowed-hook"
      assert subscription.confirmed?
      link = Grapevine::Receiver.attachment("allowed-hook")
      assert_not_nil link
      assert link.alive?

      envelope = {"type" => "request", "id" => "wire-1"}
      assert link.transmit_request(envelope)
      assert_equal envelope, transmissions.last

      unsubscribe
      assert_nil Grapevine::Receiver.attachment("allowed-hook")
    end
  end
end

module ApplicationCable
  class ConnectionTest < ActionCable::Connection::TestCase
    tests Connection

    setup do
      @previous_token = ENV["GRAPEVINE_PAIR_TOKEN"]
      ENV["GRAPEVINE_PAIR_TOKEN"] = "bridge-secret"
    end

    teardown do
      ENV["GRAPEVINE_PAIR_TOKEN"] = @previous_token
    end

    test "connects with the receiver-wide secret" do
      connect params: {token: "bridge-secret"}
      assert_not_nil connection
    end

    test "rejects a wrong secret" do
      assert_raises(ActionCable::Connection::Authorization::UnauthorizedError) do
        connect params: {token: "nope"}
      end
    end

    test "rejects a missing secret" do
      assert_raises(ActionCable::Connection::Authorization::UnauthorizedError) do
        connect params: {}
      end
    end
  end
end
