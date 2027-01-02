# frozen_string_literal: true

require "rails_helper"

RSpec.describe Billing::GenerateChargesService do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  subject(:result) { described_class.call(school: school, billing_period: billing_period) }

  let(:school) { create(:school) }
  let(:guardian) { create(:guardian, school: school, name: "Maria Silva") }
  let(:student) { create(:student, school: school, name: "Pedro Silva") }
  let(:billing_plan) { create(:billing_plan, school: school, base_amount_cents: 90_000) }
  let(:billing_period) { "2026-08" }
  let!(:student_guardian) do
    create(:student_guardian, school: school, student: student, guardian: guardian, primary_guardian: true)
  end
  let!(:contract) do
    create(:contract, school: school, student: student, billing_plan: billing_plan,
                      negotiated_amount_cents: 90_000, due_day: 10, status: "active")
  end

  it "captures immutable tuition purpose classification" do
    charge = result.data.fetch(:created_charges).first
    expect(charge.billing_purpose_code).to eq("tuition")
    expect(charge.tax_declaration_eligible).to be(false)
  end

  it "creates a pending charge for an active contract" do
    expect { result }.to change(Charge, :count).by(1)
      .and have_enqueued_job(Billing::IssueChargeJob).with(kind_of(Integer), school.id)

    charge = result.data.fetch(:created_charges).first
    expect(charge.guardian_id).to eq(guardian.id)
    expect(charge.school_id).to eq(school.id)
    expect(charge.billing_period).to eq(Date.new(2026, 8, 1))
    expect(charge.status).to eq("pending")
    expect(charge.total_amount_cents).to eq(90_000)
    expect(charge.provider_invoice_id).to be_nil
  end

  context "when the billing period is January" do
    let(:billing_period) { "2027-01" }

    it "charges half the tuition and leaves the contract unchanged" do
      charge = result.data.fetch(:created_charges).first

      expect(charge.original_amount_cents).to eq(45_000)
      expect(charge.discount_amount_cents).to eq(0)
      expect(charge.total_amount_cents).to eq(45_000)
      expect(contract.reload.negotiated_amount_cents).to eq(90_000)
      expect(billing_plan.reload.base_amount_cents).to eq(90_000)
    end

    it "rounds half up to the cent and keeps a plan discount consistent" do
      billing_plan.update!(base_amount_cents: 100_001)
      contract.update!(plan_discount: create(:plan_discount, school: school, percent: 10))

      charge = result.data.fetch(:created_charges).first

      expect(charge.original_amount_cents).to eq(50_001)
      expect(charge.total_amount_cents).to eq(45_001)
      expect(charge.discount_amount_cents).to eq(5_000)
      expect(charge.applied_discounts.sole.amount_cents).to eq(5_000)
    end

    it "halves January of any year" do
      result = described_class.call(school: school, billing_period: "2028-01")

      expect(result.data.fetch(:created_charges).first.total_amount_cents).to eq(45_000)
    end
  end

  it "charges February in full" do
    result = described_class.call(school: school, billing_period: "2027-02")

    expect(result.data.fetch(:created_charges).first.total_amount_cents).to eq(90_000)
  end

  it "spaces out the issuance of consecutive boletos" do
    other_student = create(:student, school: school)
    create(:contract, school: school, student: other_student, billing_plan: billing_plan, status: "active")
    create(:student_guardian, school: school, student: other_student, guardian: guardian, primary_guardian: true)

    freeze_time do
      result

      delays = enqueued_jobs.select { |job| job["job_class"] == "Billing::IssueChargeJob" }
                            .map { |job| job[:at] }
      expect(delays).to eq([ nil, 7.seconds.from_now.to_f ])
    end
  end

  it "normalizes billing period strings to the first day of the month" do
    result = described_class.call(school: school, billing_period: Date.new(2026, 9, 15))

    charge = result.data.fetch(:created_charges).first
    expect(charge.billing_period).to eq(Date.new(2026, 9, 1))
  end

  it "does not duplicate charges for the same period" do
    described_class.call(school: school, billing_period: billing_period)

    expect { result }.not_to change(Charge, :count)
    expect(result.data.fetch(:skipped_contract_ids)).to eq([ contract.id ])
  end

  it "creates a charge when a discarded charge exists for the same period" do
    create(:charge, school: school, contract: contract, guardian: guardian,
                    billing_period: Date.new(2026, 8, 1)).discard!

    expect { result }.to change(Charge.kept, :count).by(1)
    expect(result).to be_success
  end

  it "reports created and skipped contracts when only some already have charges" do
    other_student = create(:student, school: school)
    other_contract = create(:contract, school: school, student: other_student, billing_plan: billing_plan)
    create(:student_guardian, school: school, student: other_student, guardian: guardian, primary_guardian: true)
    create(:charge, school: school, contract: contract, guardian: guardian, billing_period: Date.new(2026, 8, 1))

    expect(result.data.fetch(:created_charges).size).to eq(1)
    expect(result.data.fetch(:created_charges).first.contract_id).to eq(other_contract.id)
    expect(result.data.fetch(:skipped_contract_ids)).to eq([ contract.id ])
  end

  it "returns success when concurrent generation loses the race" do
    responses = []
    threads = Array.new(2) do
      Thread.new { responses << described_class.call(school: school, billing_period: billing_period) }
    end
    threads.each(&:join)

    expect(Charge.kept.where(contract: contract, billing_period: Date.new(2026, 8, 1)).count).to eq(1)
    expect(responses).to all(be_success)

    created_total = responses.sum { |response| response.data.fetch(:created_charges).size }
    skipped_total = responses.sum { |response| response.data.fetch(:skipped_contract_ids).size }
    expect(created_total).to eq(1)
    expect(skipped_total).to eq(1)
  end

  describe "payer" do
    let(:other_parent) { create(:guardian, school: school) }

    before do
      create(:student_guardian, school: school, student: student, guardian: other_parent, primary_guardian: false)
    end

    it "bills the contract's financial responsible, not the primary guardian" do
      contract.update!(payer_guardian: other_parent)

      expect(result.data.fetch(:created_charges).sole.guardian_id).to eq(other_parent.id)
    end
  end

  it "reports a contract with nobody to bill, by id" do
    student_guardian.discard!

    expect { result }.not_to change(Charge, :count)
    expect(result.data.fetch(:contract_ids_without_payer)).to eq([ contract.id ])
  end

  it "raises one boleto per sibling sharing a payer, each with its own bank reference" do
    sibling = create(:student, school: school)
    create(:student_guardian, school: school, student: sibling, guardian: guardian, primary_guardian: true)
    create(:contract, school: school, student: sibling, billing_plan: billing_plan,
                      negotiated_amount_cents: 90_000, due_day: 10, status: "active")

    charges = result.data.fetch(:created_charges)

    expect(charges.map { |charge| charge.contract.student_id }).to contain_exactly(student.id, sibling.id)
    expect(charges.map(&:guardian_id)).to all(eq(guardian.id))
    expect(charges.map(&:id).uniq.size).to eq(2)
  end

  it "bills one contract per child, the standing one" do
    newer = create(:contract, school: school, student: student, billing_plan: billing_plan,
                              negotiated_amount_cents: 80_000, status: "active")

    charge = result.data.fetch(:created_charges).sole

    expect(charge.contract_id).to eq(newer.id)
  end

  it "does not bill a transferred student" do
    student.update!(status: "transferred")

    expect { result }.not_to change(Charge, :count)
  end

  it "does not bill a discarded student" do
    student.discard!

    expect { result }.not_to change(Charge, :count)
  end

  context "when the standing contract changed after the period was billed" do
    let!(:earlier_charge) do
      create(:charge, school: school, contract: contract, guardian: guardian, billing_period: Date.new(2026, 8, 1))
    end
    let!(:newer_contract) do
      create(:contract, school: school, student: student, billing_plan: billing_plan, status: "active")
    end

    it "does not bill the child twice" do
      expect { result }.not_to change(Charge, :count)
      expect(result.data.fetch(:skipped_contract_ids)).to eq([ newer_contract.id ])
    end

    it "bills the new contract when the earlier charge was cancelled" do
      earlier_charge.update_columns(status: "cancelled")

      expect(result.data.fetch(:created_charges).sole.contract_id).to eq(newer_contract.id)
    end
  end

  context "when the contract has a plan discount band" do
    let(:billing_plan) { create(:billing_plan, school: school, base_amount_cents: 100_000) }
    let(:plan_discount) { create(:plan_discount, school: school, percent: 10) }
    let!(:contract) do
      create(:contract, school: school, student: student, billing_plan: billing_plan,
                        plan_discount: plan_discount, negotiated_amount_cents: 75_000,
                        due_day: 10, status: "active")
    end

    it "applies the band from the plan base and records an applied_discount" do
      expect { result }.to change(Charge, :count).by(1)
        .and change(AppliedDiscount, :count).by(1)

      charge = result.data.fetch(:created_charges).first
      expect(charge.original_amount_cents).to eq(100_000)
      expect(charge.discount_amount_cents).to eq(10_000)
      expect(charge.total_amount_cents).to eq(90_000)

      applied = charge.applied_discounts.sole
      expect(applied.discount_type).to eq("plan_discount")
      expect(applied.amount_cents).to eq(10_000)
      expect(applied.school_id).to eq(school.id)
    end
  end

  context "when the contract has no plan discount band" do
    it "uses negotiated or base amount with zero discount" do
      charge = result.data.fetch(:created_charges).first

      expect(charge.original_amount_cents).to eq(90_000)
      expect(charge.discount_amount_cents).to eq(0)
      expect(charge.total_amount_cents).to eq(90_000)
      expect(charge.applied_discounts).to be_empty
    end
  end
end
