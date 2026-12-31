# frozen_string_literal: true

module Billing
  # The month's tuition sweep: one boleto per enrolled child, on the contract standing for that
  # child (`BulkBillableContracts`), in the name of its financial responsible (`Contract#payer`).
  # Siblings sharing a payer get one charge each.
  class GenerateChargesService < ApplicationService
    def initialize(school:, billing_period:)
      @school = school
      @billing_period = billing_period
    end

    def call
      created = []
      skipped_contract_ids = []
      without_payer = []

      billable_contracts.find_each do |contract|
        next skipped_contract_ids << contract.id if already_billed_student_ids.include?(contract.student_id)

        payer = contract.payer
        next without_payer << contract.id if payer.blank?

        create_charge_for(contract, payer, created, skipped_contract_ids)
      end

      log_summary(created, skipped_contract_ids, without_payer)

      ResponseService.success(
        data: {
          created_charges: created,
          skipped_contract_ids: skipped_contract_ids,
          contract_ids_without_payer: without_payer
        }
      )
    end

    private

    attr_reader :school, :billing_period

    def billable_contracts
      Billing::BulkBillableContracts.for(school.contracts)
                                    .includes(:billing_plan, :plan_discount, :payer_guardian, :student)
    end

    # The unique index only covers one contract per period. A child whose standing contract
    # changed may already be billed on the previous one; a cancelled charge does not count.
    def already_billed_student_ids
      @already_billed_student_ids ||= school.charges.kept
                                            .where(kind: "tuition", billing_period: normalized_billing_period)
                                            .where.not(status: "cancelled")
                                            .joins(:contract)
                                            .pluck("contracts.student_id")
                                            .to_set
    end

    def create_charge_for(contract, payer, created, skipped_contract_ids)
      ActiveRecord::Base.transaction do
        charge = build_charge(contract, payer)
        classification = classify_charge!(charge, code: "tuition")
        raise ActiveRecord::Rollback unless classification.success?

        charge.save!
        record_plan_discount!(charge, contract)
        Billing::IssueChargeJob.enqueue_spaced(charge.id, school.id, position: created.size)
        created << charge
      end
    rescue ActiveRecord::RecordNotUnique
      skipped_contract_ids << contract.id
    end

    def log_summary(created, skipped_contract_ids, without_payer)
      Rails.logger.info(
        {
          event: "charge.monthly_generated",
          school_id: school.id,
          billing_period: normalized_billing_period.to_s,
          created: created.size,
          skipped_contract_ids: skipped_contract_ids,
          contract_ids_without_payer: without_payer
        }.to_json
      )
    end

    def build_charge(contract, guardian)
      amounts = tuition_amounts_for(contract)

      school.charges.build(
        contract: contract,
        guardian: guardian,
        billing_period: normalized_billing_period,
        original_amount_cents: amounts.original_amount_cents,
        discount_amount_cents: amounts.discount_amount_cents,
        late_fee_amount_cents: 0,
        total_amount_cents: amounts.total_amount_cents,
        due_date: due_date_for(contract)
      )
    end

    def tuition_amounts_for(contract)
      Billing::TuitionChargeAmounts.for(contract, billing_period: normalized_billing_period)
    end

    def record_plan_discount!(charge, contract)
      amounts = tuition_amounts_for(contract)
      return unless amounts.plan_discount_applied

      charge.applied_discounts.create!(
        discount_type: "plan_discount",
        amount_cents: amounts.discount_amount_cents,
        school_id: school.id
      )
    end

    def normalized_billing_period
      @normalized_billing_period ||= begin
        value = billing_period
        value = Date.strptime(value, "%Y-%m") if value.is_a?(String) && value.match?(/\A\d{4}-\d{2}\z/)
        value = value.to_date unless value.is_a?(Date)

        value.beginning_of_month
      end
    end

    def due_date_for(contract)
      day = contract.due_day || 10
      Date.new(normalized_billing_period.year, normalized_billing_period.month, day)
    end

    def classify_charge!(charge, code:)
      purpose = BillingPurpose.find_or_provision!(school, code: code)
      Billing::ApplyChargeClassificationService.call(charge: charge, billing_purpose: purpose)
    end
  end
end
