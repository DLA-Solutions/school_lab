# frozen_string_literal: true

module SchoolLab
  module Integrations
    module Inter
      # HTTP 429. Transient, but on a per-minute limit: `retry_after` is the provider's
      # Retry-After in seconds, nil when it sends none.
      class RateLimitError < TransientError
        attr_reader :retry_after

        def initialize(message = nil, retry_after: nil, **context)
          super(message, **context)
          @retry_after = retry_after
        end
      end
    end
  end
end
