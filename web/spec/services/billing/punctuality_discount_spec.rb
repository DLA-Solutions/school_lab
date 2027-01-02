# frozen_string_literal: true

require "rails_helper"

RSpec.describe Billing::PunctualityDiscount do
  subject(:terms) { described_class.for(charge, settings: settings, today: today) }

  let(:settings) do
    Billing::SchoolSettings.new(early_payment_discount_percent: 10, early_payment_discount_day: 5)
  end
  let(:billing_period) { Date.new(2027, 2, 1) }
  let(:due_date) { Date.new(2027, 2, 10) }
  let(:kind) { "tuition" }
  let(:source) { "platform" }
  let(:charge) do
    Charge.new(kind: kind, source: source, billing_period: billing_period, due_date: due_date)
  end
  let(:today) { Date.new(2027, 2, 1) }

  it "grants the school's percent until its discount day" do
    expect(terms).to have_attributes(percent: 10, deadline: Date.new(2027, 2, 5))
  end

  it "still grants it on the discount day itself" do
    expect(described_class.for(charge, settings: settings, today: Date.new(2027, 2, 5))).to be_present
  end

  context "when issued after the discount day" do
    let(:today) { Date.new(2027, 2, 6) }

    it { is_expected.to be_nil }
  end

  context "when the boleto falls due before the discount day" do
    let(:due_date) { Date.new(2027, 2, 3) }

    it { expect(terms.deadline).to eq(due_date) }
  end

  context "when reissued in a later month" do
    let(:today) { Date.new(2027, 3, 1) }
    let(:due_date) { Date.new(2027, 3, 10) }

    it { is_expected.to be_nil }
  end

  context "with a January period" do
    let(:billing_period) { Date.new(2028, 1, 1) }
    let(:due_date) { Date.new(2028, 1, 10) }

    it { is_expected.to be_nil }
  end

  context "with a one-off charge" do
    let(:kind) { "one_off" }

    it { is_expected.to be_nil }
  end

  context "with a migrated charge" do
    let(:source) { "migrated" }

    it { is_expected.to be_nil }
  end

  context "when the school configured no discount" do
    let(:settings) { Billing::SchoolSettings.new }

    it { is_expected.to be_nil }
  end
end
