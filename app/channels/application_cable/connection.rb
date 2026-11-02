# frozen_string_literal: true

module ApplicationCable
  # Authenticates the receiver-wide agent secret. Fully independent of
  # the generated user-account scaffold: no session, no cookies, no user.
  class Connection < ActionCable::Connection::Base
    identified_by :agent_token_ok

    def connect
      token = request.params[:token].to_s
      expected = Grapevine::ReceiverConfig.pair_token.to_s
      reject_unauthorized_connection if expected.empty? ||
        token.empty? ||
        !ActiveSupport::SecurityUtils.secure_compare(token.ljust(64, "\0"), expected.ljust(64, "\0"))
      self.agent_token_ok = true
    end
  end
end
