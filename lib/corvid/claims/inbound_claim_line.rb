# frozen_string_literal: true

require "bigdecimal"
require "date"
require "money"
require "corvid/claims/validation"

module Corvid
  module Claims
    # One billed service line. Rendering clinician is a vault token or nil.
    InboundClaimLine = Data.define(
      :line_number, :procedure_code, :revenue_code, :modifiers, :units,
      :service_date_from, :service_date_to, :billed_amount,
      :rendering_clinician_token, :place_of_service
    ) do
      def initialize(line_number:, units:, service_date_from:, service_date_to:, billed_amount:,
                     procedure_code: nil, revenue_code: nil, modifiers: [],
                     rendering_clinician_token: nil, place_of_service: nil)
        unless line_number.instance_of?(Integer) && line_number.positive?
          raise ArgumentError, "line_number must be a positive Integer"
        end
        Validation.optional_shape!(:procedure_code, procedure_code, Validation::PROCEDURE)
        Validation.optional_shape!(:revenue_code, revenue_code, Validation::REVENUE)
        unless present_code?(procedure_code) || present_code?(revenue_code)
          raise ArgumentError, "procedure_code or revenue_code is required"
        end
        unless positive_units?(units)
          raise ArgumentError, "units must be a positive Integer or BigDecimal"
        end
        raise ArgumentError, "service_date_from must be a Date" unless service_date_from.instance_of?(Date)
        raise ArgumentError, "service_date_to must be a Date" unless service_date_to.instance_of?(Date)
        raise ArgumentError, "service_date_to must not precede service_date_from" if service_date_to < service_date_from
        raise ArgumentError, "billed_amount must be a Money" unless billed_amount.is_a?(Money)
        raise ArgumentError, "billed_amount must not be negative" if billed_amount.negative?
        Validation.optional_token!(:rendering_clinician_token, rendering_clinician_token)
        Validation.optional_shape!(:place_of_service, place_of_service, Validation::PLACE_OF_SERVICE)

        super(
          line_number: line_number,
          procedure_code: Validation.frozen_string(procedure_code),
          revenue_code: Validation.frozen_string(revenue_code),
          modifiers: frozen_modifiers!(modifiers),
          units: units,
          service_date_from: service_date_from,
          service_date_to: service_date_to,
          billed_amount: billed_amount,
          rendering_clinician_token: Validation.frozen_string(rendering_clinician_token),
          place_of_service: Validation.frozen_string(place_of_service)
        )
      end

      private

      def present_code?(value)
        value.is_a?(String) && !value.empty?
      end

      def positive_units?(units)
        (units.instance_of?(Integer) && units.positive?) ||
          (units.instance_of?(BigDecimal) && units.finite? && units.positive?)
      end

      def frozen_modifiers!(modifiers)
        raise ArgumentError, "modifiers must be an Array" unless modifiers.is_a?(Array)

        modifiers.map { |code|
          Validation.shape!(:modifier, code, Validation::MODIFIER)
          Validation.frozen_string(code)
        }.freeze
      end
    end
  end
end
