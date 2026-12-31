# frozen_string_literal: true

module Billing
  class ReissueChargeService < ApplicationService
    REISSUE_DUE_DATE_OFFSET_DAYS = 7

    def initialize(charge:, adapter: nil, new_due_date: nil)
      @charge = charge
      @adapter = adapter
      @new_due_date = new_due_date
    end

    def call
      return ResponseService.failure(code: :invalid_state_transition) unless reissuable?

      if adapter.capabilities.past_due_reissue
        reissue_in_place!
      else
        reissue_by_cancel_and_create!
      end
    end

    private

    attr_reader :charge, :new_due_date

    def adapter
      @adapter ||= Gateways::BankSlip::Registry.resolve(school: charge.school, provider: provider_name)
    end

    # Without a previous issuance there is nothing to reissue and no provider to reissue
    # through, so this fails as a state conflict rather than reaching a gateway.
    def reissuable?
      (charge.pending? || charge.overdue?) && charge.current_issuance.present?
    end

    def provider_name
      charge.current_issuance.provider
    end

    def reissue_in_place!
      charge.update!(due_date: target_due_date)
      issuance = charge.current_issuance
      request = Gateways::BankSlip::IssueRequestBuilder.from_charge(
        charge,
        idempotency_key: issuance.idempotency_key
      )
      result = adapter.issue(request)
      persist_issuance!(issuance, result)
      ResponseService.success(data: charge.reload)
    end

    def reissue_by_cancel_and_create!
      remote_result = RemoteInvoiceCancellation.new(charge: charge, adapter: adapter).call
      return remote_result if remote_result.failure?

      if invoice_settled_after_cancel?
        return ResponseService.failure(code: :provider_rejected, details: { message: "invoice settled during reissue" })
      end

      charge.update!(due_date: target_due_date)
      issue_or_defer
    end

    # The old boleto is already cancelled, so a rate-limited bank must not leave the charge
    # without one: hand the issuance to the job, which waits and retries.
    def issue_or_defer
      IssueChargeService.call(charge: charge, adapter: adapter)
    rescue Gateways::BankSlip::RateLimitError
      Billing::IssueChargeJob.set(wait: Billing::IssueChargeJob::RATE_LIMIT_WAIT_STEP)
                             .perform_later(charge.id, charge.school_id)
      ResponseService.success(data: charge.reload)
    end

    def invoice_settled_after_cancel?
      issuance = charge.charge_issuances.where(status: "cancelled").order(created_at: :desc).first
      return false unless issuance&.provider_invoice_id

      adapter.fetch_invoice(provider_invoice_id: issuance.provider_invoice_id).status == "paid"
    rescue Gateways::BankSlip::ProviderError, Gateways::BankSlip::RateLimitError
      false
    end

    def target_due_date
      new_due_date || default_due_date
    end

    def default_due_date
      BusinessDayCalendar.add_business_days(
        SchoolTimezone.today_for(charge.school),
        REISSUE_DUE_DATE_OFFSET_DAYS
      )
    end

    def persist_issuance!(issuance, result)
      ActiveRecord::Base.transaction do
        issuance.update!(
          due_date: charge.due_date,
          amount_cents: charge.total_amount_cents,
          provider_invoice_id: result.provider_invoice_id,
          boleto_url: result.boleto_url,
          digitable_line: result.digitable_line,
          barcode: result.barcode,
          our_number: result.our_number,
          pix_emv: result.pix_emv,
          last_error: nil
        )
        issuance.issue! if issuance.may_issue?
        charge.sync_invoice_cache!
      end
    end
  end
end
