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

  # -- gate round 1 regressions ------------------------------------------------------

  UNICODE_BLANKS = [ "\u00A0", "\u2003", "\uFEFF", "\u00A0\u2003", "\u3000" ].freeze
  CONTROL_CHARACTERS = [ "\0", "\u0001", "\t", "\n", "\u007F", "\u0085", "\u200B" ].freeze

  test "currency_iso cannot change on a saved row" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        saved = Corvid::CoverageSponsorship.create!(attrs)
        loaded = Corvid::CoverageSponsorship.find(saved.id)
        refute loaded.update(currency_iso: "JPY"), "a saved row must not be re-denominated"
        assert loaded.errors[:currency_iso].any?
        assert_equal "USD", Corvid::CoverageSponsorship.find(saved.id).currency_iso
        assert_equal Money.new(17_490, "USD"), Corvid::CoverageSponsorship.find(saved.id).premium_amount
      end
    end
  end

  test "identifiers made only of or padded with Unicode whitespace are refused" do
    with_tenant(TENANT) do
      %i[patient_identifier coverage_identifier facility_identifier sponsoring_organization_identifier].each do |attr|
        UNICODE_BLANKS.each do |blank|
          [ blank, "id_925#{blank}", "#{blank}id_925" ].each do |bad|
            sponsorship = Corvid::CoverageSponsorship.new(attrs(attr => bad))
            refute sponsorship.valid?, "#{attr} #{bad.inspect} should be refused"
            assert sponsorship.errors[attr].any?, "#{attr} #{bad.inspect} should be an error on #{attr}"
          end
        end
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "a coverage identifier padded with a no-break space does not save beside the plain one" do
    with_tenant(TENANT) do
      Corvid::CoverageSponsorship.create!(attrs(coverage_identifier: "cov_925"))
      refute Corvid::CoverageSponsorship.new(attrs(coverage_identifier: "cov_925\u00A0")).save
      assert_equal 1, Corvid::CoverageSponsorship.count
    end
  end

  test "identifiers containing a NUL or other control character are a validation error not an exception" do
    with_tenant(TENANT) do
      %i[patient_identifier coverage_identifier facility_identifier sponsoring_organization_identifier].each do |attr|
        CONTROL_CHARACTERS.each do |control|
          bad = "id#{control}925"
          sponsorship = Corvid::CoverageSponsorship.new(attrs(attr => bad))
          refute sponsorship.valid?, "#{attr} #{bad.inspect} should be refused"
          assert sponsorship.errors[attr].any?, "#{attr} #{bad.inspect} should be an error on #{attr}"
        end
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "an identifier with invalid encoding is a validation error not an exception" do
    with_tenant(TENANT) do
      bad = "cov_925\xFF".dup.force_encoding(Encoding::UTF_8)
      sponsorship = Corvid::CoverageSponsorship.new(attrs(coverage_identifier: bad))
      refute sponsorship.valid?
      assert sponsorship.errors[:coverage_identifier].any?
    end
  end

  test "for_coverage refuses Unicode blank padded or control-character arguments with ArgumentError" do
    with_tenant(TENANT) do
      bads = UNICODE_BLANKS + UNICODE_BLANKS.map { |b| "cov_925#{b}" } + CONTROL_CHARACTERS.map { |c| "cov#{c}d" }
      bads.each do |bad|
        error = assert_raises(ArgumentError, "coverage #{bad.inspect}") do
          Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: bad)
        end
        assert_equal "coverage_identifier must be a non-blank String", error.message
        error = assert_raises(ArgumentError, "tenant #{bad.inspect}") do
          Corvid::CoverageSponsorship.for_coverage(tenant_identifier: bad, coverage_identifier: "cov_925")
        end
        assert_equal "tenant_identifier must be a non-blank String", error.message
      end
    end
  end

  test "tenant_identifier must be a trimmed identifier String" do
    with_tenant(TENANT) do
      [ "", "  ", "\u00A0", " #{TENANT}", "#{TENANT}\u2003", "tnt\0925", 925, :tnt_925_beh ].each do |bad|
        sponsorship = Corvid::CoverageSponsorship.new(attrs.merge(tenant_identifier: bad))
        refute sponsorship.valid?, "tenant #{bad.inspect} should be refused"
        assert sponsorship.errors[:tenant_identifier].any?, "tenant #{bad.inspect} should be an error on tenant_identifier"
      end
      assert_equal 0, Corvid::CoverageSponsorship.unscoped.count
    end
  end

  test "a row cannot be written into another tenant from the current tenant context" do
    with_tenant(TENANT) do
      sponsorship = Corvid::CoverageSponsorship.new(attrs.merge(tenant_identifier: "tnt_925_other"))
      refute sponsorship.valid?
      assert sponsorship.errors[:tenant_identifier].any?
      refute sponsorship.save
      assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::CoverageSponsorship.create!(attrs.merge(tenant_identifier: "tnt_925_other"))
      end
    end
    assert_equal 0, Corvid::CoverageSponsorship.unscoped.count
  end

  test "tenant_identifier is immutable once persisted" do
    with_tenant(TENANT) do
      saved = Corvid::CoverageSponsorship.create!(attrs)
      loaded = Corvid::CoverageSponsorship.find(saved.id)
      refute loaded.update(tenant_identifier: "tnt_925_other")
      assert loaded.errors[:tenant_identifier].any?
    end
    with_tenant("tnt_925_other") do
      saved = with_tenant(TENANT) { Corvid::CoverageSponsorship.find_by!(coverage_identifier: "cov_925_beh") }
      saved.tenant_identifier = "tnt_925_other"
      refute saved.valid?, "moving a row between tenants must be refused even from the target tenant's context"
      assert saved.errors[:tenant_identifier].any?
    end
    assert_equal [ TENANT ], Corvid::CoverageSponsorship.unscoped.pluck(:tenant_identifier)
  end

  test "inspect omits the coverage_identifier value" do
    assert_includes Corvid::CoverageSponsorship::FILTERED_ATTRIBUTES, "coverage_identifier"
    assert_includes ActiveRecord::Base.filter_attributes.map(&:to_s), "coverage_identifier"
    with_tenant(TENANT) do
      coverage = "cov_925_insp_beh"
      sponsorship = Corvid::CoverageSponsorship.create!(attrs(coverage_identifier: coverage))
      refute_includes sponsorship.inspect, coverage
      refute_includes sponsorship.reload.inspect, coverage
    end
  end
end
