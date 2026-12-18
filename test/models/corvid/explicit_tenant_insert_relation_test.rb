# frozen_string_literal: true

require "test_helper"

# corvid#963: ExplicitTenantInsert on relations and associations writes the
# rows as given, never merging the relation's scope attributes into them.
class Corvid::ExplicitTenantInsertRelationTest < ActiveSupport::TestCase
  TENANT = "tnt_963_rel"
  FACILITY = "fac_963_rel"
  LINE = Corvid::PrcReferralServiceLine

  def make_referral
    Corvid::TenantContext.with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pat_963_rel", facility_identifier: FACILITY)
      Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY, status: "authorized", authorization_number: "AUTH-963-REL"
      )
    end
  end

  def line_row(referral, **overrides)
    now = Time.current
    {
      tenant_identifier: TENANT, facility_identifier: FACILITY, prc_referral_id: referral.id,
      service_code: "SVC963", service_from: Date.new(2026, 7, 1), service_through: Date.new(2026, 7, 31),
      created_at: now, updated_at: now
    }.merge(overrides)
  end

  test "an association insert_all writes the row's own referral, not the association's" do
    owner = make_referral
    other = make_referral

    with_tenant(TENANT) { owner.service_lines.insert_all([ line_row(other) ]) }

    assert_equal [ other.id ], LINE.unscoped.pluck(:prc_referral_id)
  end

  test "a where(tenant) relation does not fill in a missing tenant" do
    referral = make_referral
    row = line_row(referral).except(:tenant_identifier)

    assert_raises(ActiveRecord::NotNullViolation) do
      ActiveRecord::Base.transaction(requires_new: true) do
        LINE.unscoped.where(tenant_identifier: TENANT).insert_all([ row ])
      end
    end
    assert_equal 0, LINE.unscoped.count
  end

  test "an association upsert raises ReadOnlyRecord under an ambient tenant" do
    referral = make_referral

    assert_raises(ActiveRecord::ReadOnlyRecord) do
      with_tenant(TENANT) { referral.service_lines.upsert(line_row(referral)) }
    end
  end
end
