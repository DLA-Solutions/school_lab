# frozen_string_literal: true

module Billing
  # What a tuition charge costs in a given billing period: the contract's amounts
  # (`ContractTuitionAmounts`), halved when the period is January — every year. Only generated
  # tuition goes through here; the contract itself, and whatever reads it, keeps the full figure.
  module TuitionChargeAmounts
    HALF_PRICE_MONTH = 1

    module_function

    def for(contract, billing_period:)
      amounts = ContractTuitionAmounts.for(contract)
      return amounts unless billing_period.month == HALF_PRICE_MONTH

      original = half(amounts.original_amount_cents)
      total = half(amounts.total_amount_cents)

      amounts.with(
        original_amount_cents: original,
        discount_amount_cents: original - total,
        total_amount_cents: total
      )
    end

    # Half, rounded half up to the cent.
    def half(cents)
      (cents + 1) / 2
    end
    private_class_method :half
  end
end
