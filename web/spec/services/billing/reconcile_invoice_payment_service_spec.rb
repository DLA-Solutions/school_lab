# frozen_string_literal: true

require "rails_helper"

RSpec.describe Billing::ReconcileInvoicePaymentService do
  let(:school) { create(:school) }
  let(:adapter) { Gateways::BankSlip::Fake.new(school: school) }
  let(:charge) { create(:charge, :issued, school: school) }
  let(:issuance) { charge.current_issuance }
  let(:webhook_event) do
    create(:webhook_event,
           school: school,
           provider: "fake",
           provider_resource_id: issuance.provider_invoice_id)
  end

  before do
    adapter.seed_open_invoice!(issuance: issuance, charge: charge)
  end

  it "records payment from fetch_invoice when the invoice is paid" do
    paid_at = 2.hours.ago.change(usec: 0)
    adapter.settle_invoice!(
      provider_invoice_id: issuance.provider_invoice_id,
      payment_method: "pix",
      paid_at: paid_at
    )

    result = described_class.call(webhook_event: webhook_event, adapter: adapter)

    expect(result).to be_success
    payment = Payment.find_by(provider_payment_id: "fake-pay-#{issuance.provider_invoice_id}")
    expect(payment).to have_attributes(
      paid_amount_cents: charge.total_amount_cents,
      payment_method: "pix",
      paid_at: paid_at
    )
    expect(charge.reload).to be_paid
    expect(webhook_event.reload).to have_attributes(observed_status: "paid", processed_at: be_present)
  end

  it "does not create a payment when fetch_invoice reports the invoice is still open" do
    result = described_class.call(webhook_event: webhook_event, adapter: adapter)

    expect(result).to be_success
    expect(Payment.count).to eq(0)
    expect(charge.reload.status).to eq("pending")
    expect(webhook_event.reload.observed_status).to eq("open")
  end

  it "settles the charge when the family pays less, having earned the punctuality discount" do
    paid = (charge.total_amount_cents * 9) / 10
    invoice = adapter.fetch_invoice(provider_invoice_id: issuance.provider_invoice_id).with(
      status: "paid",
      payments: [
        Gateways::BankSlip::ValueObjects::RemotePayment.new(
          provider_payment_id: "discounted", paid_amount_cents: paid, paid_at: Time.current, payment_method: "pix"
        )
      ]
    )
    allow(adapter).to receive(:fetch_invoice).and_return(invoice)

    result = described_class.call(webhook_event: webhook_event, adapter: adapter)

    expect(result).to be_success
    expect(charge.reload).to be_paid
    expect(charge.payments.sole.paid_amount_cents).to eq(paid)
  end

  it "transitions overdue charges to paid" do
    charge.mark_overdue!
    adapter.settle_invoice!(provider_invoice_id: issuance.provider_invoice_id, payment_method: "boleto")

    described_class.call(webhook_event: webhook_event, adapter: adapter)

    expect(charge.reload).to be_paid
    expect(Payment.last.payment_method).to eq("boleto")
  end

  it "does not regress a paid charge when a later event finds the invoice still open" do
    adapter.settle_invoice!(provider_invoice_id: issuance.provider_invoice_id)
    described_class.call(webhook_event: webhook_event, adapter: adapter)
    paid_at = charge.reload.paid_at

    stale_adapter = Gateways::BankSlip::Fake.new(school: school)
    stale_adapter.seed_open_invoice!(issuance: issuance, charge: charge)
    stale_event = create(:webhook_event, school: school, provider: "fake",
                                         provider_resource_id: issuance.provider_invoice_id)

    expect do
      expect(described_class.call(webhook_event: stale_event, adapter: stale_adapter)).to be_success
    end.not_to change(Payment, :count)

    expect(charge.reload).to be_paid
    expect(charge.paid_at).to eq(paid_at)
  end

  it "is idempotent per webhook event" do
    adapter.settle_invoice!(provider_invoice_id: issuance.provider_invoice_id)
    described_class.call(webhook_event: webhook_event, adapter: adapter)
    webhook_event.reload

    expect do
      described_class.call(webhook_event: webhook_event, adapter: adapter)
    end.not_to change(Payment, :count)
  end

  it "is idempotent per provider payment id across events" do
    adapter.settle_invoice!(provider_invoice_id: issuance.provider_invoice_id)
    described_class.call(webhook_event: webhook_event, adapter: adapter)

    second_event = create(:webhook_event,
                          school: school,
                          provider: "fake",
                          provider_event_id: "evt-second",
                          provider_resource_id: issuance.provider_invoice_id)

    expect do
      described_class.call(webhook_event: second_event, adapter: adapter)
    end.not_to change(Payment, :count)
  end

  it "perserves bank-reported fine and interest" do
    adapter.settle_invoice!(
      provider_invoice_id: issuance.provider_invoice_id,
      fine_amount_cents: 500,
      interest_amount_cents: 250
    )

    described_class.call(webhook_event: webhook_event, adapter: adapter)

    payment = Payment.last
    expect(payment.paid_amount_cents).to eq(charge.total_amount_cents + 750)
    expect(payment.fine_amount_cents).to eq(500)
    expect(payment.interest_amount_cents).to eq(250)
  end

  it "records permanent provider errors without retrying" do
    allow(adapter).to receive(:fetch_invoice).and_raise(Gateways::BankSlip::ProviderError, "invalid invoice")

    result = described_class.call(webhook_event: webhook_event, adapter: adapter)

    expect(result).to be_failure
    expect(webhook_event.reload).to have_attributes(
      observed_status: "error",
      processed_at: be_present,
      processing_error: "invalid invoice"
    )
  end

  it "backfills boleto/Pix presentation fields once the invoice is refetched (simulating " \
     "Inter's asynchronous issuance, where they are nil right after issue)" do
    async_issuance = charge.charge_issuances.create!(
      school: school,
      provider: "fake",
      idempotency_key: "async-key-#{charge.id}",
      amount_cents: charge.total_amount_cents,
      due_date: charge.due_date,
      provider_invoice_id: "fake-async-1"
    )
    async_issuance.issue! if async_issuance.may_issue?
    charge.sync_invoice_cache!

    expect(async_issuance.digitable_line).to be_nil
    expect(charge.reload.boleto_url).to be_nil

    remote_invoice = Gateways::BankSlip::ValueObjects::RemoteInvoice.new(
      provider_invoice_id: "fake-async-1",
      status: "open",
      total_amount_cents: charge.total_amount_cents,
      due_date: charge.due_date,
      boleto_url: "https://fake-psp.example/boleto/fake-async-1",
      digitable_line: "23793.38128 60000.000003 00000.000400 1 93480000085000",
      barcode: "23793934800000850003381286000000000000400000",
      our_number: "00000004",
      pix_emv: "00020126580014br.gov.bcb.pixfake-async-1"
    )
    allow(adapter).to receive(:fetch_invoice).and_return(remote_invoice)

    async_event = create(:webhook_event, school: school, provider: "fake", provider_resource_id: "fake-async-1")

    result = described_class.call(webhook_event: async_event, adapter: adapter)

    expect(result).to be_success
    async_issuance.reload
    expect(async_issuance.boleto_url).to eq(remote_invoice.boleto_url)
    expect(async_issuance.digitable_line).to eq(remote_invoice.digitable_line)
    expect(async_issuance.barcode).to eq(remote_invoice.barcode)
    expect(async_issuance.our_number).to eq(remote_invoice.our_number)
    expect(async_issuance.pix_emv).to eq(remote_invoice.pix_emv)

    expect(charge.reload.boleto_url).to eq(remote_invoice.boleto_url)
    expect(charge.pix_copy_paste).to eq(remote_invoice.pix_emv)
  end

  it "records the downstream failure reason when the paid invoice cannot be recorded as a payment " \
     "(bug fix: this failure branch used to return without calling complete_event!, leaving the " \
     "webhook_event stuck at processed_at: nil / processing_error: nil forever)" do
    charge.cancel! if charge.may_cancel?
    adapter.settle_invoice!(provider_invoice_id: issuance.provider_invoice_id, payment_method: "pix")

    result = described_class.call(webhook_event: webhook_event, adapter: adapter)

    expect(result).to be_failure
    expect(result.error_code).to eq(:invalid_state_transition)
    expect(webhook_event.reload).to have_attributes(
      processed_at: be_present,
      observed_status: "paid",
      processing_error: "invalid_state_transition"
    )
    expect(Payment.count).to eq(0)
  end

  it "records AuthenticationError (a sibling of ValidationError/ProviderError, not a subclass) " \
     "instead of letting it crash the job uncaught" do
    allow(adapter).to receive(:fetch_invoice).and_raise(Gateways::BankSlip::AuthenticationError, "token expired")

    result = described_class.call(webhook_event: webhook_event, adapter: adapter)

    expect(result).to be_failure
    expect(result.error_code).to eq(:authentication_error)
    expect(webhook_event.reload).to have_attributes(
      observed_status: "error",
      processed_at: be_present,
      processing_error: "token expired"
    )
  end

  it "leaves the event unprocessed when fetch_invoice raises TransientError" do
    allow(adapter).to receive(:fetch_invoice).and_raise(Gateways::BankSlip::TransientError, "timeout")

    expect do
      described_class.call(webhook_event: webhook_event, adapter: adapter)
    end.to raise_error(Gateways::BankSlip::TransientError)

    expect(webhook_event.reload.processed_at).to be_nil
  end
end
