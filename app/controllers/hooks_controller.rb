# frozen_string_literal: true

# Raw webhook ingress. Deliberately independent of the generated
# session scaffold: no authentication filters, no CSRF, no parameter
# parsing. Payload bytes are read once, in memory, never parsed and
# never written to disk.
class HooksController < ActionController::API # rubocop:disable Rails/ApplicationController
  skip_before_action :verify_authenticity_token, raise: false

  before_action :ensure_hook_allowed!

  rescue_from Grapevine::Protocol::InvalidEnvelope, with: :payload_too_large

  def deliver
    envelope = Grapevine::Protocol.request_from_rack(
      request.env,
      hook: params[:hook],
      max_body_bytes: Grapevine::ReceiverConfig.max_body_bytes
    )

    outcome = Grapevine::Receiver.deliver(
      params[:hook], envelope,
      timeout: Grapevine::ReceiverConfig.delivery_timeout,
      max_inflight: Grapevine::ReceiverConfig.max_inflight
    )

    case outcome.status
    when :ok
      downstream = outcome.response
      downstream[:headers].each do |name, value|
        # Rack controls framing; only end-to-end headers pass through.
        next if Grapevine::Protocol::STRIPPED_RESPONSE_HEADERS.any? { |h| name.downcase == h }
        headers[name] = value
      end
      headers["Content-Type"] ||= downstream[:headers]["Content-Type"] || "application/octet-stream"
      render status: downstream[:status], body: downstream[:body]
    when :no_agent, :saturated
      render status: :service_unavailable, body: "grapevine: tunnel unavailable\n"
    else # :timeout, :failed
      # Never a false success: bounded error, provider decides on retry.
      render status: :gateway_timeout, body: "grapevine: delivery failed or timed out\n"
    end
  end

  private

  def ensure_hook_allowed!
    head :not_found unless Grapevine::ReceiverConfig.allowed_hook?(params[:hook].to_s)
  end

  def payload_too_large
    render status: :payload_too_large, body: "grapevine: body exceeds limit\n"
  end
end
