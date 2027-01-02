# frozen_string_literal: true

module Billing
  # The discount a family earns by paying tuition on time, as registered on the boleto: the
  # school's percent, until its discount day of the billing month or the due date, whichever comes
  # first. January is already billed at half price and carries none; neither do one-off and
  # migrated charges, a school that configured none, or a boleto issued after the deadline
  # (e.g. a late reissue). The charge keeps its full total — the bank collects less.
  module PunctualityDiscount
    Terms = Data.define(:percent, :deadline)

    module_function

    def for(charge, settings:, today:)
      return unless eligible?(charge)

      percent = settings.early_payment_discount_percent
      day = settings.early_payment_discount_day
      return if percent.blank? || day.blank?

      limit = charge.billing_period.change(day: day)
      return if today > limit

      Terms.new(percent: percent, deadline: [ limit, charge.due_date ].min)
    end

    def eligible?(charge)
      charge.kind == "tuition" && charge.source == "platform" &&
        charge.billing_period.month != TuitionChargeAmounts::HALF_PRICE_MONTH
    end
    private_class_method :eligible?
  end
end
