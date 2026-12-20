# frozen_string_literal: true

# corvid#963: shared setup for the PRC referral service line tests and the
# ExplicitTenantInsert tests. Synthetic identifiers only.
module PrcServiceLineFixtures
  SERVICE_FROM = Date.new(2026, 7, 1)
  SERVICE_THROUGH = Date.new(2026, 7, 31)

  # A referral, with its Case, in `tenant`, created under that tenant.
  def make_service_line_referral(tenant, facility: "fac_963", patient: "pat_963_a",
                                 authorization_number: "AUTH-963-0001")
    Corvid::TenantContext.with_tenant(tenant) do
      kase = Corvid::Case.create!(patient_identifier: patient, facility_identifier: facility)
      Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: facility, status: "authorized", authorization_number: authorization_number
      )
    end
  end

  # Attributes for a bulk-written service line on `referral`, carrying the
  # referral's own tenant and facility.
  def service_line_row(referral, **overrides)
    now = Time.current
    {
      tenant_identifier: referral.tenant_identifier, facility_identifier: referral.facility_identifier,
      prc_referral_id: referral.id, service_code: "SVC963",
      service_from: SERVICE_FROM, service_through: SERVICE_THROUGH, created_at: now, updated_at: now
    }.merge(overrides)
  end

  def service_line_snapshot
    Corvid::PrcReferralServiceLine.unscoped.order(:id)
      .pluck(:id, :tenant_identifier, :prc_referral_id, :service_code, :service_from, :service_through)
  end

  # Runs the block in a savepoint so a database error cannot poison the
  # test transaction, and returns the exception raised (or nil).
  def attempt
    ActiveRecord::Base.transaction(requires_new: true) { yield }
    nil
  rescue StandardError => e
    e
  end

  def describe(error)
    error.nil? ? "nothing was raised" : "#{error.class}: #{error.message.lines.first&.strip}"
  end
end
