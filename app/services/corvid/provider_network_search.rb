# frozen_string_literal: true

module Corvid
  # Reads one tenant's network providers by specialty and IHS/CHS acceptance.
  # Distance, availability, payer types, and PractitionerRole are not in
  # scope yet. With no criteria applied every tenant row is in `matches`
  # (it lists the network; nothing about specialty or acceptance is
  # verified). Callers who need a verified acceptance must pass
  # `accepts_ihs_chs:`. Candidate rows are loaded once and partitioned in
  # memory, so a row cannot change between the two lists. A nil specialty
  # or acceptance on a row is unknown and is never a match: it is returned
  # in unknown only when no applied criterion is a known mismatch, and left
  # out of both lists when one is.
  class ProviderNetworkSearch
    include ExplicitTenantScope

    Result = Data.define(:matches, :unknown)

    attr_reader :tenant, :facility

    def self.call(tenant:, specialty_code: nil, accepts_ihs_chs: nil)
      new(tenant:, specialty_code:, accepts_ihs_chs:).call
    end

    def initialize(tenant:, specialty_code: nil, accepts_ihs_chs: nil)
      # Non-strings are refused before any query. Nil and blank strings
      # still raise MissingTenantContextError from the shared scope.
      raise ArgumentError, "tenant must be a String" unless tenant.nil? || tenant.is_a?(String)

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

      stripped = NetworkProvider.normalize_code(value)
      raise ArgumentError, "specialty_code is not valid UTF-8" if stripped.nil?
      raise ArgumentError, "specialty_code is blank" if stripped.empty?

      stripped
    end

    def normalized_acceptance(value)
      return value if [ true, false, nil ].include?(value)

      raise ArgumentError, "accepts_ihs_chs must be true, false, or nil"
    end

    def result(specialty, acceptance)
      matches, unknown = load(known_or_nil(tenant_rows, specialty, acceptance)).partition do |row|
        match_on_applied_criteria?(row, specialty, acceptance)
      end
      Result.new(matches: matches, unknown: unknown)
    end

    def tenant_rows
      NetworkProvider.where(tenant_identifier: tenant)
    end

    # where(col: [value, nil]) keeps a known equal and an unknown, and drops
    # a known mismatch. The scope is loaded once and partitioned below.
    def known_or_nil(scope, specialty, acceptance)
      scope = scope.where(specialty_code: [ specialty, nil ]) unless specialty.nil?
      scope = scope.where(accepts_ihs_chs: [ acceptance, nil ]) unless acceptance.nil?
      scope
    end

    # A candidate already equals each requested value or is nil on that
    # column. It is a match when every applied criterion is non-nil.
    def match_on_applied_criteria?(row, specialty, acceptance)
      (specialty.nil? || !row.specialty_code.nil?) &&
        (acceptance.nil? || !row.accepts_ihs_chs.nil?)
    end

    def load(scope)
      scope.order(:practitioner_identifier).to_a
    end
  end
end
