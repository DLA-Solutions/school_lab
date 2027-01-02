# frozen_string_literal: true

module Gateways
  module BankSlip
    module ValueObjects
      module IntegerCents
        module_function

        def coerce!(value, attribute_name)
          raise ArgumentError, "#{attribute_name} must be an Integer, got #{value.class}" if value.is_a?(BigDecimal)
          raise ArgumentError, "#{attribute_name} must be an Integer" unless value.is_a?(Integer)

          value
        end
      end

      Address = Data.define(:street, :number, :complement, :neighborhood, :city, :state, :postal_code) do
        def initialize(*)
          super
        end
      end

      Customer = Data.define(:name, :document_number, :email, :phone, :address) do
        def initialize(name:, document_number:, email: nil, phone: nil, address: nil)
          super
        end
      end

      IssueRequest = Data.define(
        :idempotency_key,
        :total_amount_cents,
        :due_date,
        :customer,
        :service_description,
        :school_id,
        :charge_id,
        :interest_rate_percent,
        :early_payment_discount_percent,
        :fine_type,
        :fine_rate_percent,
        :fine_amount_cents,
        :student_name,
        :early_payment_discount_deadline
      ) do
        def initialize(idempotency_key:, total_amount_cents:, due_date:, customer:, service_description: nil,
                       school_id: nil, charge_id: nil, interest_rate_percent: nil,
                       early_payment_discount_percent: nil, fine_type: nil, fine_rate_percent: nil,
                       fine_amount_cents: nil, student_name: nil,
                       early_payment_discount_deadline: nil)
          super(
            idempotency_key: idempotency_key,
            total_amount_cents: IntegerCents.coerce!(total_amount_cents, :total_amount_cents),
            due_date: due_date,
            customer: customer,
            service_description: service_description,
            school_id: school_id,
            charge_id: charge_id,
            interest_rate_percent: interest_rate_percent,
            early_payment_discount_percent: early_payment_discount_percent,
            fine_type: fine_type,
            fine_rate_percent: fine_rate_percent,
            fine_amount_cents: fine_amount_cents.nil? ? nil : IntegerCents.coerce!(fine_amount_cents, :fine_amount_cents),
            student_name: student_name,
            early_payment_discount_deadline: early_payment_discount_deadline
          )
        end
      end

      Issuance = Data.define(
        :provider_invoice_id,
        :boleto_url,
        :digitable_line,
        :barcode,
        :our_number,
        :pix_emv,
        :status,
        :amount_cents
      ) do
        # Cora/Fake always pass all five presentation fields — their issuance call is
        # synchronous and the provider hands back a complete boleto+Pix immediately. Inter's
        # issuance is asynchronous: the only synchronous response is a request id, so its
        # adapter builds an Issuance with these left nil and backfills them later from a
        # reconciliation re-fetch (see Billing::ReconcileInvoicePaymentService).
        def initialize(provider_invoice_id:, status:, boleto_url: nil, digitable_line: nil, barcode: nil,
                       our_number: nil, pix_emv: nil, amount_cents: nil)
          StatusNormalizer::INTERNAL_STATUSES.include?(status.to_s) || raise(ArgumentError, "invalid status: #{status}")

          super(
            provider_invoice_id: provider_invoice_id,
            boleto_url: boleto_url,
            digitable_line: digitable_line,
            barcode: barcode,
            our_number: our_number,
            pix_emv: pix_emv,
            status: status,
            amount_cents: amount_cents.nil? ? nil : IntegerCents.coerce!(amount_cents, :amount_cents)
          )
        end
      end

      RemotePayment = Data.define(
        :provider_payment_id,
        :paid_amount_cents,
        :paid_at,
        :payment_method,
        :fine_amount_cents,
        :interest_amount_cents
      ) do
        def initialize(provider_payment_id:, paid_amount_cents:, paid_at:, payment_method:,
                       fine_amount_cents: 0, interest_amount_cents: 0)
          super(
            provider_payment_id: provider_payment_id,
            paid_amount_cents: IntegerCents.coerce!(paid_amount_cents, :paid_amount_cents),
            paid_at: paid_at,
            payment_method: payment_method,
            fine_amount_cents: IntegerCents.coerce!(fine_amount_cents, :fine_amount_cents),
            interest_amount_cents: IntegerCents.coerce!(interest_amount_cents, :interest_amount_cents)
          )
        end
      end

      RemoteInvoice = Data.define(
        :provider_invoice_id,
        :status,
        :total_amount_cents,
        :due_date,
        :payments,
        :boleto_url,
        :digitable_line,
        :barcode,
        :our_number,
        :pix_emv,
        :payer_cpf,
        :payer_name
      ) do
        # Cora never carries presentation fields here — issuance already captured them via
        # Issuance, and fetch_invoice's payload has no boleto/Pix block. Inter's single
        # GET /cobranca/v3/cobrancas/{id} response carries both the invoice status and the
        # boleto/Pix presentation in one payload, and that same GET backs fetch_invoice — so
        # its adapter passes these through here to backfill ChargeIssuance after the fact.
        #
        # `payer_cpf`/`payer_name` are plain, optional passthrough strings (no coercion beyond
        # whatever the caller already normalized) — used by Billing::ImportExternalBoletosService
        # to match a bank-created boleto to a guardian. Only Inter's ResponseParser populates
        # them today (see docs/open-questions.md); every other provider/invoice leaves them nil.
        def initialize(provider_invoice_id:, status:, total_amount_cents:, due_date:, payments: [],
                       boleto_url: nil, digitable_line: nil, barcode: nil, our_number: nil, pix_emv: nil,
                       payer_cpf: nil, payer_name: nil)
          StatusNormalizer::INTERNAL_STATUSES.include?(status.to_s) || raise(ArgumentError, "invalid status: #{status}")

          super(
            provider_invoice_id: provider_invoice_id,
            status: status.to_s,
            total_amount_cents: IntegerCents.coerce!(total_amount_cents, :total_amount_cents),
            due_date: due_date,
            payments: payments,
            boleto_url: boleto_url,
            digitable_line: digitable_line,
            barcode: barcode,
            our_number: our_number,
            pix_emv: pix_emv,
            payer_cpf: payer_cpf,
            payer_name: payer_name
          )
        end
      end

      Event = Data.define(
        :provider,
        :provider_event_id,
        :event_type,
        :provider_resource_id,
        :payload
      )
    end
  end
end
