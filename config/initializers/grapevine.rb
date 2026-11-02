# frozen_string_literal: true

# Receiver-wide static configuration for the Grapevine bridge.
# Slice 02 replaces this with validated grapevine.toml support; the
# receiver side remains environment-driven.

module Grapevine
  module ReceiverConfig
    module_function

    def pair_token
      ENV["GRAPEVINE_PAIR_TOKEN"]
    end

    def allowed_hooks
      (ENV["GRAPEVINE_HOOKS"] || "").split(",").map(&:strip).reject(&:empty?)
    end

    def allowed_hook?(name)
      allowed_hooks.include?(name)
    end

    def delivery_timeout
      Float(ENV["GRAPEVINE_DELIVERY_TIMEOUT"] || 15)
    end

    def max_body_bytes
      Integer(ENV["GRAPEVINE_MAX_BODY_BYTES"] || 1_048_576)
    end

    def max_inflight
      Integer(ENV["GRAPEVINE_MAX_INFLIGHT"] || 20)
    end

    # Origins the Action Cable endpoint accepts handshake requests from.
    # The non-browser agent sends its own Origin header (the receiver's
    # public origin); production must set this explicitly.
    def allowed_origins
      if (configured = ENV["GRAPEVINE_ALLOWED_ORIGINS"])
        configured.split(",").map(&:strip).reject(&:empty?)
      elsif Rails.env.local?
        [%r{\Ahttps?://(localhost|127\.0\.0\.1|\[::1\])(:\d+)?\z}]
      else
        []
      end
    end
  end
end

Rails.application.config.action_cable.allowed_request_origins = Grapevine::ReceiverConfig.allowed_origins
