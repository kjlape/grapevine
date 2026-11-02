# frozen_string_literal: true

# The single tunnel channel. On subscription the agent claims a static,
# receiver-configured hook name; the agent can never authorize a new
# hook, supply a destination, or alter receiver routing.
class TunnelChannel < ActionCable::Channel::Base
  def subscribed
    hook = params[:hook].to_s
    return reject unless Grapevine::ReceiverConfig.allowed_hook?(hook)

    @link = Grapevine::AgentLink.new(self)
    return reject unless Grapevine::Receiver.attach(hook, @link)

    @hook = hook
  end

  def unsubscribed
    Grapevine::Receiver.detach(@link) if @link
  end

  # Correlated destination acknowledgement from the agent. Runs on a
  # Cable worker thread, never on a waiting ingress thread. ActionCable
  # passes the full message data to arity-1 actions.
  def response(data)
    payload = data[:envelope] || data["envelope"] || {}
    id = (payload[:id] || payload["id"]).to_s
    Grapevine::Receiver.complete(id, payload, connection: @link)
  end

  # The agent could not reach the destination at all; no fabricated HTTP
  # status travels the wire. The receiver answers the provider 504.
  def delivery_failed(data)
    id = (data[:id] || data["id"]).to_s
    Grapevine::Receiver.fail_attempt(id, connection: @link)
  end
end
