# frozen_string_literal: true

module Corvid
  # One service and date span that a PRC referral asks for or authorizes
  # (corvid#963). Coverage confirmation matches a planned service against
  # these rows, so a line must name a service code and an inclusive span
  # whose end is not before its start. The database refuses the same
  # malformed rows through check constraints, so a bulk write cannot widen
  # what a referral is taken to cover.
  #
  # A line belongs to the tenant of its referral. A line whose tenant
  # differs from its referral's is refused rather than silently moved.
  class PrcReferralServiceLine < ::ActiveRecord::Base
    self.table_name = "corvid_prc_referral_service_lines"

    include TenantScoped
    include ExplicitTenantInsert

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    validates :service_code, presence: true
    validates :service_from, presence: true
    validates :service_through, presence: true
    validate :span_not_reversed
    validate :tenant_matches_referral

    private

    def span_not_reversed
      return if service_from.nil? || service_through.nil?
      return if service_through >= service_from

      errors.add(:service_through, "cannot be before service_from")
    end

    # Absence is not a match: a referral with a blank tenant is refused too.
    def tenant_matches_referral
      return if prc_referral.nil?

      referral_tenant = prc_referral.tenant_identifier
      return if referral_tenant.present? && referral_tenant == tenant_identifier

      errors.add(:tenant_identifier, "must match the referral's tenant")
    end
  end
end
