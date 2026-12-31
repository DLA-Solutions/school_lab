# frozen_string_literal: true

require "rails_helper"

RSpec.describe Billing::IssueChargeJob, type: :job do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:school) { create(:school) }
  let!(:billing_settings) { create(:school_billing_settings, :issuance_ready, school: school) }
  let!(:provider_config) { create(:school_payment_provider, school: school, provider: "fake") }
  let(:guardian) { create(:guardian, school: school) }
  # No due date override: the factory default sits ahead of the clock, and issuance rejects a
  # charge already past due. An absolute date breaks every example here once the clock passes it.
  let(:charge) { create(:charge, school: school, guardian: guardian) }
  let(:adapter) { instance_double(Gateways::BankSlip::Fake) }
  let(:issuance_result) do
    Gateways::BankSlip::ValueObjects::Issuance.new(
      provider_invoice_id: "fake-invoice-job",
      boleto_url: "https://fake.test/boleto",
      digitable_line: "23793.38128 60000.000003 00000.000400 1 93480000085000",
      barcode: "23793934800000850003381286000000000000400000",
      our_number: "00000004",
      pix_emv: "000201pix",
      status: "open"
    )
  end

  before do
    allow(Gateways::BankSlip::Registry).to receive(:resolve).and_return(adapter)
    allow(adapter).to receive(:issue).and_return(issuance_result)
  end

  it "issues the charge through the service" do
    described_class.perform_now(charge.id, school.id)

    expect(charge.reload.provider_invoice_id).to eq("fake-invoice-job")
  end

  it "retries transient provider failures and leaves the issuance pending" do
    allow(adapter).to receive(:issue).and_raise(Gateways::BankSlip::TransientError, "Provider timeout")

    expect { described_class.perform_now(charge.id, school.id) }
      .to change { SolidQueue::Job.where(class_name: described_class.name).count }.by(1)

    expect(charge.reload.current_issuance.status).to eq("pending")
  end

  it "records the complete transient provider error as JSON on the pending issuance" do
    allow(adapter).to receive(:issue).and_raise(
      Gateways::BankSlip::TransientError.new(
        "Provider server error (503)", http_status: 503,
                                       provider_response: { "message" => "unavailable for 123.456.789-00" }
      )
    )

    described_class.perform_now(charge.id, school.id)

    stored = charge.reload.current_issuance.last_error
    expect(JSON.parse(stored)).to include(
      "error_class" => "Gateways::BankSlip::TransientError",
      "message" => "Provider server error (503)",
      "http_status" => 503,
      "provider_response" => { "message" => "unavailable for [CPF]" }
    )
    expect(stored).not_to include("123.456.789-00")
  end

  it "marks the issuance failed with the same JSON shape once retries are exhausted" do
    allow(adapter).to receive(:issue).and_raise(Gateways::BankSlip::TransientError, "Provider timeout")
    job = described_class.new(charge.id, school.id)
    allow(job).to receive(:executions).and_return(described_class::MAX_ATTEMPTS)

    job.perform_now

    issuance = charge.reload.current_issuance
    expect(issuance.status).to eq("failed")
    expect(JSON.parse(issuance.last_error)).to include(
      "error_class" => "Gateways::BankSlip::TransientError", "message" => "Provider timeout"
    )
  end

  it "does not retry permanent provider failures and records them on the issuance" do
    allow(adapter).to receive(:issue).and_raise(
      Gateways::BankSlip::AuthenticationError, "Provider authentication failed (401)"
    )

    expect { described_class.perform_now(charge.id, school.id) }
      .not_to change { SolidQueue::Job.where(class_name: described_class.name).count }

    issuance = charge.reload.current_issuance
    expect(issuance.status).to eq("failed")
    expect(JSON.parse(issuance.last_error)).to include(
      "error_class" => "Gateways::BankSlip::AuthenticationError",
      "message" => "Provider authentication failed (401)"
    )
  end

  describe "rate limits (429)" do
    let(:rate_limit) { Gateways::BankSlip::RateLimitError.new("Provider rate limit (429)", http_status: 429) }

    def retried_job
      SolidQueue::Job.where(class_name: described_class.name).order(:id).last
    end

    it "retries at least a minute later and issues the charge on the next attempt" do
      attempts = 0
      allow(adapter).to receive(:issue) { (attempts += 1) == 1 ? raise(rate_limit) : issuance_result }

      freeze_time do
        described_class.perform_now(charge.id, school.id)

        expect(retried_job.scheduled_at).to be >= 1.minute.from_now
        expect(charge.reload.current_issuance.status).to eq("pending")
      end

      described_class.perform_now(charge.id, school.id)

      expect(charge.reload.provider_invoice_id).to eq("fake-invoice-job")
      expect(charge.current_issuance.status).to eq("issued")
    end

    it "waits for the provider's Retry-After when it is longer" do
      allow(adapter).to receive(:issue).and_raise(
        Gateways::BankSlip::RateLimitError.new("Provider rate limit (429)", retry_after: 600)
      )

      freeze_time do
        described_class.perform_now(charge.id, school.id)

        expect(retried_job.scheduled_at).to be >= 10.minutes.from_now
      end
    end

    it "keeps the issuance pending past the generic attempt limit" do
      allow(adapter).to receive(:issue).and_raise(rate_limit)
      job = described_class.new(charge.id, school.id)
      job.executions = described_class::MAX_ATTEMPTS

      expect { job.perform_now }
        .to change { SolidQueue::Job.where(class_name: described_class.name).count }.by(1)

      expect(charge.reload.current_issuance.status).to eq("pending")
    end

    it "marks the issuance failed once the rate limit attempts are exhausted" do
      allow(adapter).to receive(:issue).and_raise(rate_limit)
      job = described_class.new(charge.id, school.id)
      job.executions = described_class::RATE_LIMIT_MAX_ATTEMPTS - 1

      expect { job.perform_now }.to raise_error(Gateways::BankSlip::RateLimitError)

      expect(charge.reload.current_issuance.status).to eq("failed")
    end
  end

  it "does not persist jobs when charge generation rolls back" do
    guardian = create(:guardian, school: school)
    student = create(:student, school: school)
    billing_plan = create(:billing_plan, school: school, base_amount_cents: 90_000)
    contract = create(:contract, school: school, student: student, billing_plan: billing_plan,
                                 negotiated_amount_cents: 90_000, due_day: 10, status: "active")
    create(:student_guardian, school: school, student: student, guardian: guardian, primary_guardian: true)

    allow(Billing::IssueChargeJob).to receive(:perform_later).and_raise(ActiveRecord::Rollback)

    expect do
      Billing::GenerateChargesService.call(school: school, billing_period: Date.current.next_month.strftime("%Y-%m"))
    end.not_to change(Charge, :count)

    expect(SolidQueue::Job.where(class_name: Billing::IssueChargeJob.name)).to be_empty
  end
end
