# frozen_string_literal: true

require "test_helper"

# corvid#925: behaviour of Corvid::CoverageSponsorship beyond the pinned
# spec in coverage_sponsorship_test.rb. Synthetic data only.
class Corvid::CoverageSponsorshipBehaviourTest < ActiveSupport::TestCase
  TENANT = "tnt_925_beh"
  ORG = "org_925_beh"
  PAID_THROUGH = Date.new(2026, 6, 30)
  TODAY = Date.new(2026, 6, 15)

  def attrs(**overrides)
    {
      facility_identifier: "fac_925_beh",
      patient_identifier: "pt_925_beh",
      coverage_identifier: "cov_925_beh",
      sponsor_type: "tribal",
      sponsoring_organization_identifier: ORG,
      premium_amount_cents: 17_490,
      premium_paid_through: PAID_THROUGH
    }.merge(overrides)
  end

  def raw_row(overrides = {})
    now = Time.current
    attrs.merge(tenant_identifier: TENANT, currency_iso: "USD", created_at: now, updated_at: now).merge(overrides)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  # -- building needs a tenant ---------------------------------------------------

  test "building without a tenant context raises and writes nothing" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::CoverageSponsorship.new(attrs) }
    with_tenant(TENANT) { assert_equal 0, Corvid::CoverageSponsorship.count }
  end

  test "a record built inside a tenant context takes that tenant" do
    with_tenant(TENANT) do
      assert_equal TENANT, Corvid::CoverageSponsorship.new(attrs).tenant_identifier
    end
  end

  # -- loaded rows ----------------------------------------------------------------

  test "a loaded row is valid and its premium status reads the stored day" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        Corvid::CoverageSponsorship.create!(attrs)
        loaded = Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: "cov_925_beh")
        assert loaded.valid?, loaded.errors.full_messages.inspect
        assert_equal :paid_through, loaded.premium_status(as_of: PAID_THROUGH)
        assert_equal :lapsed, loaded.premium_status(as_of: PAID_THROUGH + 1)
        assert_equal Money.new(17_490, "USD"), loaded.premium_amount
      end
    end
  end

  test "a loaded row can be updated with a new paid-through day" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        Corvid::CoverageSponsorship.create!(attrs)
        loaded = Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: "cov_925_beh")
        assert loaded.update(premium_paid_through: "2026-07-31"), loaded.errors.full_messages.inspect
        assert_equal Date.new(2026, 7, 31), loaded.reload.premium_paid_through
      end
    end
  end

  test "a loaded row refuses a bad replacement value" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        Corvid::CoverageSponsorship.create!(attrs)
        loaded = Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: "cov_925_beh")
        refute loaded.update(premium_amount_cents: 174.9)
        refute loaded.update(premium_amount_cents: 17_490, premium_paid_through: "2026-02-30")
        assert_equal 17_490, loaded.reload.premium_amount_cents
        assert_equal PAID_THROUGH, loaded.premium_paid_through
      end
    end
  end

  # -- unaccepted values never read as known ------------------------------------

  test "an unaccepted premium or currency gives no Money" do
    [
      { premium_amount_cents: "17490" },
      { premium_amount_cents: 174.9 },
      { premium_amount_cents: -1 },
      { currency_iso: "usd" },
      { currency_iso: "ZZZ" }
    ].each do |bad|
      sponsorship = with_tenant(TENANT) { Corvid::CoverageSponsorship.new(attrs(**bad)) }
      assert_nil sponsorship.premium_amount, bad.inspect
      refute sponsorship.premium_amount_known?, bad.inspect
    end
  end

  test "an unaccepted paid-through value is could_not_determine not paid or lapsed" do
    [ "2026-6-30", "03/04/2026", Time.utc(2026, 6, 30), DateTime.new(2026, 6, 30) ].each do |bad|
      sponsorship = with_tenant(TENANT) { Corvid::CoverageSponsorship.new(attrs(premium_paid_through: bad)) }
      assert_equal :could_not_determine, sponsorship.premium_status(as_of: TODAY), bad.inspect
    end
  end

  test "a known non-USD currency is accepted" do
    with_tenant(TENANT) do
      sponsorship = Corvid::CoverageSponsorship.new(attrs(currency_iso: "CAD"))
      assert sponsorship.valid?, sponsorship.errors.full_messages.inspect
      assert_equal Money.new(17_490, "CAD"), sponsorship.premium_amount
    end
  end

  # -- database constraints beyond the pinned spec ---------------------------------

  test "the database rejects organization rules by sponsor type" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(sponsor_type: "self") ]) }
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(sponsoring_organization_identifier: nil) ]) }
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(sponsoring_organization_identifier: "  ") ]) }
      Corvid::CoverageSponsorship.insert_all([
        raw_row(coverage_identifier: "cov_925_self", sponsor_type: "self", sponsoring_organization_identifier: nil),
        raw_row(coverage_identifier: "cov_925_emp", sponsor_type: "employer", sponsoring_organization_identifier: nil)
      ])
      assert_equal 2, Corvid::CoverageSponsorship.count
    end
  end

  test "the database rejects blank identifiers and a malformed currency" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(patient_identifier: " ") ]) }
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(coverage_identifier: "") ]) }
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(facility_identifier: " ") ]) }
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(currency_iso: "usd") ]) }
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end
end
