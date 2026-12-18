# frozen_string_literal: true

require "test_helper"
require "bigdecimal"

# corvid#925 (part of #188, slice 1 of 4): a coverage records who sponsors
# its premium. Corvid has no local Coverage table, so one tenant-scoped row
# per (tenant, coverage) records the sponsorship of that coverage.
#
# Missing data fails closed: a nil premium is unknown (never Money zero) and
# a nil paid-through date is could_not_determine (never paid, never lapsed).
class Corvid::CoverageSponsorshipTest < ActiveSupport::TestCase
  TENANT = "tnt_925"
  OTHER_TENANT = "tnt_925_other"
  FACILITY = "fac_925"
  ORG = "org_925_sponsor_a"
  ORG_B = "org_925_sponsor_b"
  PAID_THROUGH = Date.new(2026, 6, 30)
  TODAY = Date.new(2026, 6, 15)

  def build_sponsorship(**attrs)
    Corvid::CoverageSponsorship.new(
      {
        facility_identifier: FACILITY,
        patient_identifier: "pt_925_a",
        coverage_identifier: "cov_925_a",
        sponsor_type: "tribal",
        sponsoring_organization_identifier: ORG,
        premium_amount_cents: 17_490,
        premium_paid_through: PAID_THROUGH
      }.merge(attrs)
    )
  end

  def record(**attrs)
    build_sponsorship(**attrs).tap(&:save!)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(overrides = {})
    now = Time.current
    {
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      patient_identifier: "pt_925_raw",
      coverage_identifier: "cov_925_raw",
      sponsor_type: "tribal",
      sponsoring_organization_identifier: ORG,
      premium_amount_cents: 17_490,
      currency_iso: "USD",
      premium_paid_through: PAID_THROUGH,
      created_at: now,
      updated_at: now
    }.merge(overrides)
  end

  def assert_invalid_on(sponsorship, attribute, message = nil)
    refute sponsorship.valid?, message || "expected #{attribute} to be refused"
    assert sponsorship.errors[attribute].any?, message || "expected an error on #{attribute}"
  end

  # -- schema -----------------------------------------------------------------

  test "table is corvid_coverage_sponsorships with the pinned columns" do
    assert_equal "corvid_coverage_sponsorships", Corvid::CoverageSponsorship.table_name
    expected = %w[
      id tenant_identifier facility_identifier patient_identifier coverage_identifier
      sponsor_type sponsoring_organization_identifier premium_amount_cents currency_iso
      premium_paid_through created_at updated_at
    ]
    assert_equal expected.sort, Corvid::CoverageSponsorship.column_names.sort
  end

  test "column types nullability and currency default are pinned" do
    cols = Corvid::CoverageSponsorship.columns_hash
    %w[tenant_identifier patient_identifier coverage_identifier sponsor_type currency_iso].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    %w[facility_identifier sponsoring_organization_identifier premium_amount_cents premium_paid_through].each do |c|
      assert_equal true, cols.fetch(c).null, "#{c} should be nullable"
    end
    assert_equal :integer, cols.fetch("premium_amount_cents").type
    assert_equal :date, cols.fetch("premium_paid_through").type
    assert_equal :string, cols.fetch("currency_iso").type
    assert_equal 3, cols.fetch("currency_iso").limit
    assert_equal "USD", cols.fetch("currency_iso").default
  end

  test "there is no dollar or float premium column" do
    names = Corvid::CoverageSponsorship.column_names
    refute_includes names, "premium_amount"
    assert_empty Corvid::CoverageSponsorship.columns.select { |c| %i[float decimal].include?(c.type) }.map(&:name)
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::CoverageSponsorship.first
    end
  end

  test "building a sponsorship without a tenant context raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::CoverageSponsorship.new(
        patient_identifier: "pt_925_no_ctx",
        coverage_identifier: "cov_925_no_ctx",
        sponsor_type: "self"
      )
    end
  end

  # -- 1. a valid tribal sponsorship ------------------------------------------

  test "a valid tribal sponsorship saves and reads back the same cents and Money" do
    with_tenant(TENANT) do
      saved = record
      sponsorship = Corvid::CoverageSponsorship.find(saved.id)
      assert_equal TENANT, sponsorship.tenant_identifier
      assert_equal FACILITY, sponsorship.facility_identifier
      assert_equal "pt_925_a", sponsorship.patient_identifier
      assert_equal "cov_925_a", sponsorship.coverage_identifier
      assert_equal "tribal", sponsorship.sponsor_type
      assert_equal ORG, sponsorship.sponsoring_organization_identifier
      assert_equal 17_490, sponsorship.premium_amount_cents
      assert_instance_of Integer, sponsorship.premium_amount_cents
      assert_equal "USD", sponsorship.currency_iso
      assert_equal PAID_THROUGH, sponsorship.premium_paid_through
      assert_equal Money.new(17_490, "USD"), sponsorship.premium_amount
      assert sponsorship.premium_amount_known?
    end
  end

  test "rows take the current tenant when none is given" do
    with_tenant(TENANT) do
      assert_equal TENANT, record(coverage_identifier: "cov_925_tenant").tenant_identifier
    end
  end

  # -- 2. sponsor types ---------------------------------------------------------

  test "SPONSOR_TYPES is exactly tribal self employer federal and frozen" do
    assert_equal %w[tribal self employer federal], Corvid::CoverageSponsorship::SPONSOR_TYPES
    assert_predicate Corvid::CoverageSponsorship::SPONSOR_TYPES, :frozen?
  end

  test "every sponsor type is accepted with a valid shape" do
    with_tenant(TENANT) do
      Corvid::CoverageSponsorship::SPONSOR_TYPES.each_with_index do |type, i|
        org = type == "self" ? nil : "org_925_type_#{i}"
        sponsorship = record(
          coverage_identifier: "cov_925_type_#{i}",
          sponsor_type: type,
          sponsoring_organization_identifier: org
        )
        assert sponsorship.persisted?, type
      end
    end
  end

  test "an unknown or miscased or blank or nil sponsor_type is refused and nothing is saved" do
    with_tenant(TENANT) do
      [ "unknown", "Tribal", "TRIBAL", "", " tribal", nil, :tribal ].each do |bad|
        sponsorship = build_sponsorship(coverage_identifier: "cov_925_bad_type", sponsor_type: bad)
        assert_invalid_on(sponsorship, :sponsor_type, "sponsor_type #{bad.inspect} should be refused")
        refute sponsorship.save
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "the database rejects an unknown sponsor_type" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(sponsor_type: "unknown") ]) }
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(sponsor_type: "Tribal") ]) }
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      Corvid::CoverageSponsorship.insert_all([ raw_row ])
      assert_equal 1, Corvid::CoverageSponsorship.count
    end
  end

  test "the database rejects a missing tenant patient or coverage identifier" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::CoverageSponsorship.unscoped.insert_all([ raw_row(tenant_identifier: nil) ]) }
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(patient_identifier: nil) ]) }
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(coverage_identifier: nil) ]) }
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(sponsor_type: nil) ]) }
      assert_equal 0, Corvid::CoverageSponsorship.unscoped.count
    end
  end

  # -- 3. sponsoring organization identifier ---------------------------------

  test "a tribal sponsorship requires a sponsoring organization identifier" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        sponsorship = build_sponsorship(sponsoring_organization_identifier: blank)
        assert_invalid_on(sponsorship, :sponsoring_organization_identifier,
          "tribal with #{blank.inspect} organization should be refused")
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "a self sponsorship must not name a sponsoring organization" do
    with_tenant(TENANT) do
      sponsorship = build_sponsorship(sponsor_type: "self", sponsoring_organization_identifier: ORG)
      assert_invalid_on(sponsorship, :sponsoring_organization_identifier)

      ok = build_sponsorship(sponsor_type: "self", sponsoring_organization_identifier: nil)
      assert ok.valid?, ok.errors.full_messages.inspect
    end
  end

  test "a present sponsoring organization identifier must be a trimmed non-blank String" do
    with_tenant(TENANT) do
      %w[employer federal tribal].each do |type|
        [ " #{ORG}", "#{ORG} ", "", "  ", 925, :org_925_sym, [ ORG ] ].each do |bad|
          sponsorship = build_sponsorship(sponsor_type: type, sponsoring_organization_identifier: bad)
          assert_invalid_on(sponsorship, :sponsoring_organization_identifier,
            "#{type} organization #{bad.inspect} should be refused")
        end
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "employer and federal sponsorships may leave the organization unknown" do
    with_tenant(TENANT) do
      %w[employer federal].each do |type|
        sponsorship = build_sponsorship(sponsor_type: type, sponsoring_organization_identifier: nil)
        assert sponsorship.valid?, "#{type}: #{sponsorship.errors.full_messages.inspect}"
      end
    end
  end

  # -- 4. premium amount in cents ---------------------------------------------

  test "a nil premium is unknown and premium_amount is nil not Money zero" do
    with_tenant(TENANT) do
      sponsorship = record(coverage_identifier: "cov_925_nil_premium", premium_amount_cents: nil)
      sponsorship.reload
      assert_nil sponsorship.premium_amount_cents
      assert_nil sponsorship.premium_amount
      refute sponsorship.premium_amount_known?
    end
  end

  test "a zero premium is a known zero" do
    with_tenant(TENANT) do
      sponsorship = record(coverage_identifier: "cov_925_zero_premium", premium_amount_cents: 0)
      sponsorship.reload
      assert_equal 0, sponsorship.premium_amount_cents
      assert_equal Money.new(0, "USD"), sponsorship.premium_amount
      assert sponsorship.premium_amount_known?
    end
  end

  test "a non-Integer premium is refused and never coerced or truncated" do
    with_tenant(TENANT) do
      [ 174.9, 17_490.0, "17490", "174.90", BigDecimal("17490"), true, Rational(17_490, 1), [ 17_490 ] ].each do |bad|
        sponsorship = build_sponsorship(coverage_identifier: "cov_925_bad_cents", premium_amount_cents: bad)
        assert_invalid_on(sponsorship, :premium_amount_cents, "premium #{bad.inspect} (#{bad.class}) should be refused")
        refute sponsorship.save
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "MAX_PREMIUM_AMOUNT_CENTS is fifty thousand dollars a month" do
    assert_equal 5_000_000, Corvid::CoverageSponsorship::MAX_PREMIUM_AMOUNT_CENTS
  end

  test "a negative premium is refused" do
    with_tenant(TENANT) do
      [ -1, -17_490 ].each do |bad|
        assert_invalid_on(build_sponsorship(premium_amount_cents: bad), :premium_amount_cents, bad.inspect)
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "a premium above the max is refused and exactly the max is accepted" do
    with_tenant(TENANT) do
      max = Corvid::CoverageSponsorship::MAX_PREMIUM_AMOUNT_CENTS
      assert_invalid_on(build_sponsorship(premium_amount_cents: max + 1), :premium_amount_cents)
      assert_invalid_on(build_sponsorship(premium_amount_cents: 2**40), :premium_amount_cents)

      edge = record(coverage_identifier: "cov_925_max", premium_amount_cents: max)
      assert_equal max, edge.reload.premium_amount_cents
      assert_equal 1, Corvid::CoverageSponsorship.count
    end
  end

  test "the database rejects a negative or above-max premium" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(premium_amount_cents: -1) ]) }
      assert_db_rejects { Corvid::CoverageSponsorship.insert_all([ raw_row(premium_amount_cents: 5_000_001) ]) }
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "the database accepts a nil zero and exactly-max premium" do
    with_tenant(TENANT) do
      Corvid::CoverageSponsorship.insert_all([
        raw_row(coverage_identifier: "cov_925_db_nil", premium_amount_cents: nil),
        raw_row(coverage_identifier: "cov_925_db_zero", premium_amount_cents: 0),
        raw_row(coverage_identifier: "cov_925_db_max", premium_amount_cents: 5_000_000)
      ])
      assert_equal 3, Corvid::CoverageSponsorship.count
    end
  end

  test "there is no dollar or float setter for the premium" do
    with_tenant(TENANT) do
      refute Corvid::CoverageSponsorship.new.respond_to?(:premium_amount=)
      refute Corvid::CoverageSponsorship.method_defined?(:premium_amount=)
    end
  end

  # -- 5. currency ------------------------------------------------------------

  test "currency_iso defaults to USD" do
    with_tenant(TENANT) do
      assert_equal "USD", build_sponsorship.currency_iso
      assert_equal "USD", record(coverage_identifier: "cov_925_ccy").reload.currency_iso
    end
  end

  test "an unknown or lowercase currency code is refused" do
    with_tenant(TENANT) do
      [ "ZZZ", "usd", "", "US", nil ].each do |bad|
        sponsorship = build_sponsorship(coverage_identifier: "cov_925_bad_ccy", currency_iso: bad)
        assert_invalid_on(sponsorship, :currency_iso, "currency #{bad.inspect} should be refused")
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  # -- 6. premium_paid_through ------------------------------------------------

  test "a nil premium_paid_through is allowed as unknown" do
    with_tenant(TENANT) do
      sponsorship = record(coverage_identifier: "cov_925_nil_paid", premium_paid_through: nil)
      assert_nil sponsorship.reload.premium_paid_through
    end
  end

  test "premium_paid_through accepts a Date or a real ISO day" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        iso = build_sponsorship(premium_paid_through: "2026-07-31")
        assert iso.valid?, iso.errors.full_messages.inspect
        assert_equal Date.new(2026, 7, 31), iso.premium_paid_through

        date = build_sponsorship(premium_paid_through: Date.new(2026, 7, 31))
        assert date.valid?, date.errors.full_messages.inspect
      end
    end
  end

  test "premium_paid_through refuses Time DateTime locale impossible and integer values" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        [
          Time.utc(2026, 6, 30),
          DateTime.new(2026, 6, 30),
          Time.zone.local(2026, 6, 30),
          "03/04/2026",
          "2026-02-30",
          "2026-6-30",
          "not a date",
          20_260_630,
          true
        ].each do |bad|
          sponsorship = build_sponsorship(coverage_identifier: "cov_925_bad_date", premium_paid_through: bad)
          assert_invalid_on(sponsorship, :premium_paid_through,
            "premium_paid_through #{bad.class} #{bad.inspect} should be refused")
          refute sponsorship.save
        end
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "premium_paid_through before 2000-01-01 is refused and the floor is accepted" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        assert_invalid_on(build_sponsorship(premium_paid_through: Date.new(1999, 12, 31)), :premium_paid_through)
        floor = build_sponsorship(premium_paid_through: Date.new(2000, 1, 1))
        assert floor.valid?, floor.errors.full_messages.inspect
      end
    end
  end

  test "the database rejects premium_paid_through before 2000-01-01" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::CoverageSponsorship.insert_all([ raw_row(premium_paid_through: Date.new(1999, 12, 31)) ])
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "premium_paid_through more than two years after today is refused" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        edge = build_sponsorship(premium_paid_through: TODAY + 2.years)
        assert edge.valid?, edge.errors.full_messages.inspect

        beyond = build_sponsorship(premium_paid_through: TODAY + 2.years + 1.day)
        assert_invalid_on(beyond, :premium_paid_through)
      end
    end
  end

  # -- 7. premium_status ------------------------------------------------------

  test "PREMIUM_STATUSES is exactly paid_through lapsed could_not_determine" do
    assert_equal %i[paid_through lapsed could_not_determine], Corvid::CoverageSponsorship::PREMIUM_STATUSES
    assert_predicate Corvid::CoverageSponsorship::PREMIUM_STATUSES, :frozen?
  end

  test "premium_status is could_not_determine when premium_paid_through is unknown" do
    with_tenant(TENANT) do
      sponsorship = build_sponsorship(premium_paid_through: nil)
      status = sponsorship.premium_status(as_of: TODAY)
      assert_equal :could_not_determine, status
      refute_equal :paid_through, status
      refute_equal :lapsed, status
    end
  end

  test "premium_status is paid_through on and before the paid-through day" do
    with_tenant(TENANT) do
      sponsorship = build_sponsorship(premium_paid_through: PAID_THROUGH)
      assert_equal :paid_through, sponsorship.premium_status(as_of: PAID_THROUGH)
      assert_equal :paid_through, sponsorship.premium_status(as_of: PAID_THROUGH - 1)
    end
  end

  test "premium_status is lapsed (determined no) after the paid-through day" do
    with_tenant(TENANT) do
      sponsorship = build_sponsorship(premium_paid_through: PAID_THROUGH)
      assert_equal :lapsed, sponsorship.premium_status(as_of: PAID_THROUGH + 1)
    end
  end

  test "premium_status always returns one of PREMIUM_STATUSES" do
    with_tenant(TENANT) do
      [ nil, PAID_THROUGH ].each do |paid|
        sponsorship = build_sponsorship(premium_paid_through: paid)
        [ PAID_THROUGH - 1, PAID_THROUGH, PAID_THROUGH + 1 ].each do |as_of|
          assert_includes Corvid::CoverageSponsorship::PREMIUM_STATUSES, sponsorship.premium_status(as_of: as_of)
        end
      end
    end
  end

  test "premium_status requires a Date as_of and the error omits the value" do
    with_tenant(TENANT) do
      sponsorship = build_sponsorship(premium_paid_through: PAID_THROUGH)
      [
        DateTime.new(2026, 6, 15, 10, 0, 0),
        Time.utc(2026, 6, 15, 10, 0, 0),
        "2026-06-15",
        nil,
        20_260_615
      ].each do |bad|
        error = assert_raises(ArgumentError, "as_of #{bad.class} should raise") do
          sponsorship.premium_status(as_of: bad)
        end
        refute_includes error.message, bad.to_s unless bad.nil?
        refute_includes error.message, "2026-06-15"
      end
    end
  end

  # -- 8. lookup by coverage, tenant explicit ---------------------------------

  test "for_coverage returns the given tenant's row" do
    with_tenant(TENANT) { record(coverage_identifier: "cov_925_lookup") }
    with_tenant(TENANT) do
      found = Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: "cov_925_lookup")
      refute_nil found
      assert_equal TENANT, found.tenant_identifier
      assert_equal "cov_925_lookup", found.coverage_identifier
    end
  end

  test "for_coverage returns nil when nothing is recorded" do
    with_tenant(TENANT) do
      assert_nil Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: "cov_925_none")
    end
  end

  test "for_coverage never returns another tenant's row for the same coverage identifier" do
    with_tenant(OTHER_TENANT) do
      record(coverage_identifier: "cov_925_shared", sponsoring_organization_identifier: ORG_B)
    end

    with_tenant(TENANT) do
      assert_nil Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: "cov_925_shared")
    end
  end

  test "for_coverage filters by the given tenant even when it differs from the current context" do
    with_tenant(TENANT) { record(coverage_identifier: "cov_925_ctx", sponsoring_organization_identifier: ORG) }
    with_tenant(OTHER_TENANT) do
      record(coverage_identifier: "cov_925_ctx", sponsoring_organization_identifier: ORG_B)
    end

    with_tenant(TENANT) do
      found = Corvid::CoverageSponsorship.for_coverage(tenant_identifier: OTHER_TENANT, coverage_identifier: "cov_925_ctx")
      refute(found && found.tenant_identifier == TENANT, "must never return the context tenant's row for another tenant")
      assert(found.nil? || found.tenant_identifier == OTHER_TENANT)

      mine = Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: "cov_925_ctx")
      assert_equal TENANT, mine.tenant_identifier
      assert_equal ORG, mine.sponsoring_organization_identifier
    end

    with_tenant(OTHER_TENANT) do
      found = Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: "cov_925_ctx")
      refute(found && found.tenant_identifier == OTHER_TENANT, "must never return the context tenant's row for another tenant")
    end
  end

  test "for_coverage refuses a non-String or blank tenant or coverage identifier" do
    with_tenant(TENANT) do
      [ nil, "", "  ", 925, :tnt_925 ].each do |bad|
        assert_raises(ArgumentError, "tenant #{bad.inspect}") do
          Corvid::CoverageSponsorship.for_coverage(tenant_identifier: bad, coverage_identifier: "cov_925_a")
        end
        assert_raises(ArgumentError, "coverage #{bad.inspect}") do
          Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: bad)
        end
      end
    end
  end

  test "for_coverage without a tenant context raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: "cov_925_a")
    end
  end

  test "another tenant's sponsorships are invisible" do
    with_tenant(TENANT) { record(coverage_identifier: "cov_925_iso") }
    with_tenant(OTHER_TENANT) do
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::CoverageSponsorship.count }
  end

  # -- 9. uniqueness ------------------------------------------------------------

  test "a second sponsorship for the same tenant and coverage is a validation error" do
    with_tenant(TENANT) do
      record(coverage_identifier: "cov_925_dup")
      dup = build_sponsorship(coverage_identifier: "cov_925_dup", sponsoring_organization_identifier: ORG_B)
      refute dup.valid?, "a duplicate (tenant, coverage) should be a validation error"
      refute dup.save
      assert_equal 1, Corvid::CoverageSponsorship.count
    end
  end

  test "the database unique index rejects a duplicate tenant and coverage" do
    with_tenant(TENANT) do
      Corvid::CoverageSponsorship.insert_all([ raw_row(coverage_identifier: "cov_925_db_dup") ])
      assert_raises(ActiveRecord::RecordNotUnique) do
        ActiveRecord::Base.transaction(requires_new: true) do
          Corvid::CoverageSponsorship.insert_all!([ raw_row(coverage_identifier: "cov_925_db_dup") ])
        end
      end
      assert_equal 1, Corvid::CoverageSponsorship.count
    end
  end

  test "the same coverage identifier under another tenant is allowed" do
    with_tenant(TENANT) { record(coverage_identifier: "cov_925_both") }
    with_tenant(OTHER_TENANT) do
      assert record(coverage_identifier: "cov_925_both").persisted?
    end
    assert_equal 2, Corvid::CoverageSponsorship.unscoped.where(coverage_identifier: "cov_925_both").count
  end

  # -- 10. identifiers ----------------------------------------------------------

  test "patient_identifier and coverage_identifier are required trimmed Strings" do
    with_tenant(TENANT) do
      %i[patient_identifier coverage_identifier].each do |attr|
        [ nil, "", "   ", " pt_925_pad", "pt_925_pad ", 925, :pt_925_sym, [ "pt_925_x" ] ].each do |bad|
          sponsorship = build_sponsorship(attr => bad)
          assert_invalid_on(sponsorship, attr, "#{attr} #{bad.inspect} should be refused")
        end
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "facility_identifier may be nil but not blank padded or non-String" do
    with_tenant(TENANT) do
      [ "", "  ", " #{FACILITY}", "#{FACILITY} ", 925, :fac_925 ].each do |bad|
        assert_invalid_on(build_sponsorship(facility_identifier: bad), :facility_identifier,
          "facility #{bad.inspect} should be refused")
      end
      assert record(coverage_identifier: "cov_925_no_fac", facility_identifier: nil).persisted?
      assert_equal 1, Corvid::CoverageSponsorship.count
    end
  end

  # -- 11. inspect ---------------------------------------------------------------

  test "inspect omits the patient_identifier value" do
    with_tenant(TENANT) do
      patient = "pt_925_insp"
      sponsorship = record(patient_identifier: patient, coverage_identifier: "cov_925_insp")
      refute_includes sponsorship.inspect, patient
      refute_includes sponsorship.reload.inspect, patient
    end
  end

  # -- 12. migration ---------------------------------------------------------------

  test "the create migration exists and uses a reversible change method" do
    paths = Dir[Corvid::Engine.root.join("db/migrate/*_create_corvid_coverage_sponsorships.rb").to_s]
    assert_equal 1, paths.size, "expected one *_create_corvid_coverage_sponsorships.rb migration"
    source = File.read(paths.first)
    assert_match(/def change\b/, source)
    refute_match(/def (up|down)\b/, source)
    refute_match(/\bexecute\b/, source)
  end

  # -- 13. no eligibility or payment effect ----------------------------------------

  test "saving a sponsorship does not change alternate resource checks" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_925_arc", lifecycle_status: "intake", facility_identifier: FACILITY)
      referral = Corvid::PrcReferral.create!(case: kase, referral_identifier: "ref_925_arc")
      Corvid::AlternateResourceCheck.create!(prc_referral: referral, resource_type: "medicaid", status: "not_enrolled")
      Corvid::AlternateResourceCheck.create!(prc_referral: referral, resource_type: "medicare_b", status: "not_checked")
      before = Corvid::AlternateResourceCheck.order(:id).pluck(:id, :status)

      record(patient_identifier: "pt_925_arc", coverage_identifier: "cov_925_arc")

      assert_equal before, Corvid::AlternateResourceCheck.order(:id).pluck(:id, :status)
    end
  end
end
