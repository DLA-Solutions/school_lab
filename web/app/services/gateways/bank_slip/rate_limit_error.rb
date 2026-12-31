# frozen_string_literal: true

module Gateways
  module BankSlip
    # The provider refused the call for exceeding its rate limit (HTTP 429). `retry_after` is in
    # seconds, nil when the provider does not say.
    class RateLimitError < TransientError
      attr_reader :retry_after

      def initialize(message = nil, retry_after: nil, **context)
        super(message, **context)
        @retry_after = retry_after
      end
    end
  end
end
