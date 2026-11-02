# frozen_string_literal: true

module Grapevine
  # Adapter around an Action Cable channel exposing the narrow interface
  # the Receiver registry needs: liveness and envelope transmission.
  # Identity is the adapter instance itself, so stale/evicted links can
  # never complete attempts they no longer own.
  class AgentLink
    def initialize(channel)
      @channel = channel
    end

    def alive?
      connection = @channel.connection
      return false unless connection
      connection.respond_to?(:connected?) ? connection.connected? : true
    rescue
      false
    end

    # Direct, in-process transmission to the attached subscription.
    # Returns false if the socket is gone; never queues and never
    # persists the envelope through any Cable pub/sub adapter.
    def transmit_request(envelope)
      # Channel#transmit is private and routes through pub/sub wrappers;
      # connection#transmit is the public, direct, in-process socket write.
      @channel.connection.transmit(identifier: @channel.identifier, message: envelope)
      true
    rescue
      false
    end
  end
end
