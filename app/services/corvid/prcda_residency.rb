# frozen_string_literal: true

module Corvid
  # Whether a county was inside a program's PRC delivery area on a date of
  # service (42 CFR 136.22). Reads the version effective that day and does
  # not write. evaluate requires a current tenant and raises
  # MissingTenantContextError before any input is classified, so a missing
  # tenant is never reported as could_not_determine. Missing program,
  # county, or date, a county that is not a five-digit FIPS, no effective
  # version, or more than one effective version is could_not_determine.
  # That is a failure to determine, and it is never reported as in or out.
  class PrcdaResidency
    STATUSES = %i[in out could_not_determine].freeze
    UNDETERMINED_REASONS = %i[
      missing_program
      missing_county
      unmapped_county
      missing_date
      no_effective_version
      ambiguous_versions
    ].freeze

    Result = Data.define(
      :status,
      :reason,
      :version_id,
      :basis_citation,
      :effective_on,
      :expires_on
    ) do
      def in?
        status == :in
      end

      def out?
        status == :out
      end

      def could_not_determine?
        status == :could_not_determine
      end

      def determined?
        in? || out?
      end
    end

    class << self
      def evaluate(program_identifier:, county_fips:, date_of_service:)
        Corvid::TenantContext.require_tenant!
        reason = input_reason(program_identifier, county_fips, date_of_service)
        return undetermined(reason) if reason

        decide(versions_effective_on(program_identifier, date_of_service), county_fips)
      end

      private

      def input_reason(program_identifier, county_fips, date_of_service)
        return :missing_program unless program_present?(program_identifier)

        county_reason = county_problem(county_fips)
        return county_reason if county_reason
        return :missing_date unless date_of_service.instance_of?(::Date)

        nil
      end

      # A non-String is missing, not looked up under a coerced text form.
      def program_present?(program_identifier)
        program_identifier.is_a?(String) && !program_identifier.strip.empty?
      end

      def county_problem(county_fips)
        return :missing_county if county_fips.nil?
        return :missing_county if county_fips.is_a?(String) && county_fips.strip.empty?
        return if county_fips.is_a?(String) && PrcDeliveryAreaVersion::FIPS.match?(county_fips)

        :unmapped_county
      end

      def versions_effective_on(program_identifier, date_of_service)
        PrcDeliveryAreaVersion.where(program_identifier: program_identifier)
                              .effective_on_date(date_of_service)
                              .limit(2)
                              .to_a
      end

      def decide(versions, county_fips)
        return undetermined(:no_effective_version) if versions.empty?
        return undetermined(:ambiguous_versions) if versions.size > 1

        decided(versions.first, county_fips)
      end

      def decided(version, county_fips)
        status = version.county_fips_codes.include?(county_fips) ? :in : :out
        result_for(status: status, reason: nil, version: version)
      end

      def undetermined(reason)
        result_for(status: :could_not_determine, reason: reason, version: nil)
      end

      def result_for(status:, reason:, version:)
        Result.new(
          status: status,
          reason: reason,
          version_id: version&.id,
          basis_citation: version&.basis_citation,
          effective_on: version&.effective_on,
          expires_on: version&.expires_on
        )
      end
    end
  end
end
