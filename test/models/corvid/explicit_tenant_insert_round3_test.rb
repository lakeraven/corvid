# frozen_string_literal: true

require "test_helper"

# corvid#963, review round 3: upsert and upsert_all on service lines could
# overwrite another tenant's line through an id conflict, because the
# tenant check looks only at the incoming rows. Both confirmation tables
# refuse upsert outright; insert-only bulk writes stay available.
class Corvid::ExplicitTenantInsertRound3Test < ActiveSupport::TestCase
  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"
  FACILITY = "fac_963"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)

  def make_referral(tenant)
    Corvid::TenantContext.with_tenant(tenant) do
      kase = Corvid::Case.create!(patient_identifier: "pat_963_a", facility_identifier: FACILITY)
      Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY, status: "authorized", authorization_number: "AUTH-963-0001"
      )
    end
  end

  def line_row(referral, **overrides)
    now = Time.current
    {
      tenant_identifier: referral.tenant_identifier, facility_identifier: FACILITY,
      prc_referral_id: referral.id, service_code: "SVC963",
      service_from: FROM, service_through: THROUGH, created_at: now, updated_at: now
    }.merge(overrides)
  end

  def snapshot
    Corvid::PrcReferralServiceLine.unscoped.order(:id)
      .pluck(:id, :tenant_identifier, :prc_referral_id, :service_code, :service_from, :service_through)
  end

  UPSERTS = {
    upsert: ->(row) { Corvid::PrcReferralServiceLine.upsert(row) },
    upsert_all: ->(row) { Corvid::PrcReferralServiceLine.upsert_all([ row ]) }
  }.freeze

  UPSERTS.each do |name, writer|
    test "#{name} on service lines cannot overwrite another tenant's line through an id conflict" do
      Corvid::PrcReferralServiceLine.insert_all([ line_row(make_referral(OTHER_TENANT)) ])
      before = snapshot
      victim_id = before.first.first
      attacker = make_referral(TENANT)
      hostile = line_row(attacker, id: victim_id, service_code: "SVC999",
                                   service_from: Date.new(1900, 1, 1), service_through: Date.new(2199, 12, 31))

      assert_raises(ActiveRecord::ReadOnlyRecord) { writer.call(hostile) }
      with_tenant(TENANT) do
        assert_raises(ActiveRecord::ReadOnlyRecord) { writer.call(hostile) }
      end
      assert_equal before, snapshot
    end

    test "#{name} on service lines is refused even for a new row" do
      row = line_row(make_referral(TENANT))
      assert_raises(ActiveRecord::ReadOnlyRecord) { writer.call(row) }
      assert_empty snapshot
    end
  end

  test "insert-only bulk writes stay available on service lines" do
    Corvid::PrcReferralServiceLine.insert_all([ line_row(make_referral(TENANT)) ])
    assert_equal 1, snapshot.size
  end
end
