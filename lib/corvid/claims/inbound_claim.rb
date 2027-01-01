# frozen_string_literal: true

require "corvid/claims/inbound_claim_line"
require "corvid/claims/other_payer_payment"
require "corvid/claims/validation"

module Corvid
  module Claims
    # Vendor-neutral inbound claim. Identifying fields are vault tokens
    # (or :unmatched). Raw demographics and diagnosis codes never appear.
    InboundClaim = Data.define(
      :tenant_identifier, :source_file_token, :claim_control_token,
      :patient_token, :billing_provider_npi, :claim_type, :lines,
      :diagnosis_token, :subscriber_token, :other_payer_payments,
      :bill_type, :drg
    ) do
      def initialize(tenant_identifier:, source_file_token:, claim_control_token:,
                     patient_token:, billing_provider_npi:, claim_type:, lines:,
                     diagnosis_token: nil, subscriber_token: nil, other_payer_payments: [],
                     bill_type: nil, drg: nil)
        unless tenant_identifier.is_a?(String) && !tenant_identifier.strip.empty?
          raise ArgumentError, "tenant_identifier must be present"
        end
        Validation.token!(:source_file_token, source_file_token)
        Validation.token!(:claim_control_token, claim_control_token)
        unless patient_token == :unmatched || Validation.patient_token?(patient_token)
          raise ArgumentError, "patient_token must be :unmatched or a vault token"
        end
        Validation.optional_shape!(:billing_provider_npi, billing_provider_npi, Validation::NPI)
        unless Validation::CLAIM_TYPES.include?(claim_type)
          raise ArgumentError, "claim_type must be professional or institutional"
        end
        Validation.optional_token!(:diagnosis_token, diagnosis_token)
        Validation.optional_token!(:subscriber_token, subscriber_token)
        Validation.optional_shape!(:bill_type, bill_type, Validation::BILL_TYPE)
        Validation.optional_shape!(:drg, drg, Validation::DRG)

        super(
          tenant_identifier: Validation.frozen_string(tenant_identifier),
          source_file_token: Validation.frozen_string(source_file_token),
          claim_control_token: Validation.frozen_string(claim_control_token),
          patient_token: Validation.frozen_string(patient_token),
          billing_provider_npi: Validation.frozen_string(billing_provider_npi),
          claim_type: claim_type,
          lines: frozen_lines!(lines),
          diagnosis_token: Validation.frozen_string(diagnosis_token),
          subscriber_token: Validation.frozen_string(subscriber_token),
          other_payer_payments: frozen_payments!(other_payer_payments),
          bill_type: Validation.frozen_string(bill_type),
          drg: Validation.frozen_string(drg)
        )
        ensure_single_currency!
      end

      def patient_matched?
        patient_token != :unmatched
      end

      private

      def frozen_lines!(lines)
        raise ArgumentError, "lines must be an Array" unless lines.is_a?(Array)
        raise ArgumentError, "lines must not be empty" if lines.empty?
        unless lines.all? { |line| line.instance_of?(InboundClaimLine) }
          raise ArgumentError, "lines must hold InboundClaimLine values"
        end
        numbers = lines.map(&:line_number)
        raise ArgumentError, "lines must have unique line_number" unless numbers.uniq.size == numbers.size

        lines.dup.freeze
      end

      def frozen_payments!(payments)
        raise ArgumentError, "other_payer_payments must be an Array" unless payments.is_a?(Array)
        unless payments.all? { |payment| payment.instance_of?(OtherPayerPayment) }
          raise ArgumentError, "other_payer_payments must hold OtherPayerPayment values"
        end

        payments.dup.freeze
      end

      def ensure_single_currency!
        currencies = lines.map { |line| line.billed_amount.currency }
        other_payer_payments.each do |payment|
          currencies << payment.paid_amount.currency unless payment.paid_amount.nil?
        end
        raise ArgumentError, "claim amounts must use a single currency" if currencies.uniq.size > 1
      end
    end
  end
end
