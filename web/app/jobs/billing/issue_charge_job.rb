# frozen_string_literal: true

module Billing
  class IssueChargeJob < ApplicationJob
    queue_as :billing

    MAX_ATTEMPTS = 5

    # Banco Inter limits calls per minute: space a school's batch out, and on a 429 wait whole
    # minutes (longer on each attempt, about 35 minutes end to end).
    BATCH_SPACING = 7.seconds
    RATE_LIMIT_MAX_ATTEMPTS = 10
    RATE_LIMIT_WAIT_STEP = 1.minute
    RATE_LIMIT_MAX_WAIT = 5.minutes
    # Spreads the retries of a batch so they do not all come back at the same instant.
    RATE_LIMIT_JITTER_SECONDS = 30

    retry_on Gateways::BankSlip::TransientError, wait: :polynomially_longer, attempts: MAX_ATTEMPTS
    # Declared after the generic handler so it takes precedence for rate limits.
    rescue_from Gateways::BankSlip::RateLimitError, with: :retry_after_rate_limit

    discard_on ActiveRecord::RecordNotFound

    # `position` is the charge's place (from zero) in the batch being enqueued.
    def self.enqueue_spaced(charge_id, school_id, position:)
      return perform_later(charge_id, school_id) if position.zero?

      set(wait: position * BATCH_SPACING).perform_later(charge_id, school_id)
    end

    def perform(charge_id, school_id)
      school = School.kept.find(school_id)
      charge = school.charges.kept.find(charge_id)

      result = Billing::IssueChargeService.call(charge: charge)
      log_permanent_failure(charge, result) if result.failure?
    rescue Gateways::BankSlip::TransientError => e
      handle_transient_failure(charge, e)
      raise
    end

    private

    # The service already recorded the failure on the issuance; surface it for ops too.
    def log_permanent_failure(charge, result)
      Rails.logger.error(
        {
          event: "billing.issue_charge.permanent_failure",
          school_id: charge.school_id,
          charge_id: charge.id,
          error_code: result.error_code
        }.to_json
      )
    end

    def handle_transient_failure(charge, error)
      issuance = charge.current_issuance
      return unless issuance

      issuance.update!(last_error: Billing::IssuanceErrorSerializer.call(error))
      max_attempts = error.is_a?(Gateways::BankSlip::RateLimitError) ? RATE_LIMIT_MAX_ATTEMPTS : MAX_ATTEMPTS
      issuance.mark_failed! if executions >= max_attempts && issuance.may_mark_failed?
    end

    def retry_after_rate_limit(error)
      raise error if executions >= RATE_LIMIT_MAX_ATTEMPTS

      backoff = [ executions * RATE_LIMIT_WAIT_STEP, RATE_LIMIT_MAX_WAIT ].min
      wait = [ backoff.to_i, error.retry_after.to_i ].max

      retry_job wait: (wait + rand(RATE_LIMIT_JITTER_SECONDS)).seconds
    end
  end
end
