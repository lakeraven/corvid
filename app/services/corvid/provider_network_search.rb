# frozen_string_literal: true

module Corvid
  # Reads one tenant's network providers by specialty and IHS/CHS acceptance.
  # Distance, availability, payer types, and PractitionerRole are not in
  # scope yet. A nil specialty or acceptance on a row is unknown and is
  # never a match: it is returned in unknown only when no applied criterion
  # is a known mismatch, and left out of both lists when one is.
  class ProviderNetworkSearch
    include ExplicitTenantScope

    Result = Data.define(:matches, :unknown)

    attr_reader :tenant, :facility

    def self.call(tenant:, specialty_code: nil, accepts_ihs_chs: nil)
      new(tenant:, specialty_code:, accepts_ihs_chs:).call
    end

    def initialize(tenant:, specialty_code: nil, accepts_ihs_chs: nil)
      assign_explicit_scope!(tenant: tenant, facility: nil)
      @specialty_code = specialty_code
      @accepts_ihs_chs = accepts_ihs_chs
    end

    def call
      guard_ambient_tenant!
      specialty = normalized_specialty(specialty_code)
      acceptance = normalized_acceptance(accepts_ihs_chs)
      with_service_tenant { result(specialty, acceptance) }
    end

    private

    attr_reader :specialty_code, :accepts_ihs_chs

    def normalized_specialty(value)
      return if value.nil?
      raise ArgumentError, "specialty_code must be a String" unless value.is_a?(String)

      stripped = value.strip
      raise ArgumentError, "specialty_code is blank" if stripped.empty?

      stripped
    end

    def normalized_acceptance(value)
      return value if [ true, false, nil ].include?(value)

      raise ArgumentError, "accepts_ihs_chs must be true, false, or nil"
    end

    def result(specialty, acceptance)
      matched = equals(tenant_rows, specialty, acceptance)
      unknown = known_or_nil(tenant_rows, specialty, acceptance).where.not(id: matched.select(:id))
      Result.new(matches: load(matched), unknown: load(unknown))
    end

    def tenant_rows
      NetworkProvider.where(tenant_identifier: tenant)
    end

    def equals(scope, specialty, acceptance)
      scope = scope.where(specialty_code: specialty) unless specialty.nil?
      scope = scope.where(accepts_ihs_chs: acceptance) unless acceptance.nil?
      scope
    end

    # where(col: [value, nil]) keeps a known equal and an unknown, and drops
    # a known mismatch. Subtracting matches leaves only the unknowns.
    def known_or_nil(scope, specialty, acceptance)
      scope = scope.where(specialty_code: [ specialty, nil ]) unless specialty.nil?
      scope = scope.where(accepts_ihs_chs: [ acceptance, nil ]) unless acceptance.nil?
      scope
    end

    def load(scope)
      scope.order(:practitioner_identifier).to_a
    end
  end
end
