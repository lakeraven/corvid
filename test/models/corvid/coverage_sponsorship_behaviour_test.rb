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
        assert_equal "coverage_identifier must be 1 to 255 printable ASCII characters with no spaces", error.message
        error = assert_raises(ArgumentError, "tenant #{bad.inspect}") do
          Corvid::CoverageSponsorship.for_coverage(tenant_identifier: bad, coverage_identifier: "cov_925")
        end
        assert_equal "tenant_identifier must be 1 to 255 printable ASCII characters with no spaces", error.message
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

  # -- gate round 2 regressions ------------------------------------------------------

  MULTIPARAMETER_FEB_30 = {
    "premium_paid_through(1i)" => "2026", "premium_paid_through(2i)" => "2", "premium_paid_through(3i)" => "30"
  }.freeze

  def multiparameter(year, month, day)
    {
      "premium_paid_through(1i)" => year.to_s,
      "premium_paid_through(2i)" => month.to_s,
      "premium_paid_through(3i)" => day.to_s
    }
  end

  def saved_row
    Corvid::CoverageSponsorship.create!(attrs)
    Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: "cov_925_beh")
  end

  test "an impossible paid-through day as multiparameter attributes is refused on a new row" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        sponsorship = Corvid::CoverageSponsorship.new(attrs.except(:premium_paid_through).merge(MULTIPARAMETER_FEB_30))
        refute sponsorship.valid?, "2026-02-30 must not roll forward into 2026-03-02"
        assert sponsorship.errors[:premium_paid_through].any?
        assert_equal :could_not_determine, sponsorship.premium_status(as_of: TODAY)
        refute sponsorship.save
        assert_equal 0, Corvid::CoverageSponsorship.count
      end
    end
  end

  test "an impossible paid-through day as a Hash is refused on a new row" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        sponsorship = Corvid::CoverageSponsorship.new(attrs(premium_paid_through: { 1 => 2026, 2 => 2, 3 => 30 }))
        refute sponsorship.valid?, "2026-02-30 must not roll forward into 2026-03-02"
        assert sponsorship.errors[:premium_paid_through].any?
        assert_equal :could_not_determine, sponsorship.premium_status(as_of: TODAY)
        refute sponsorship.save
        assert_equal 0, Corvid::CoverageSponsorship.count
      end
    end
  end

  test "an impossible paid-through day as multiparameter attributes or a Hash is refused on a persisted row" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        loaded = saved_row
        [ [ 2027, 2, 31 ], [ 2026, 6, 31 ] ].each do |year, month, day|
          [ multiparameter(year, month, day), { premium_paid_through: { 1 => year, 2 => month, 3 => day } } ].each do |bad|
            row = Corvid::CoverageSponsorship.find(loaded.id)
            refute row.update(bad), "#{bad.inspect} must be refused"
            assert row.errors[:premium_paid_through].any?, "#{bad.inspect} must be an error on premium_paid_through"
            assert_equal PAID_THROUGH, Corvid::CoverageSponsorship.find(loaded.id).premium_paid_through
          end
        end
      end
    end
  end

  test "a Hash whose rolled-forward day equals the stored day is still refused" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        Corvid::CoverageSponsorship.create!(attrs(premium_paid_through: Date.new(2026, 7, 1)))
        row = Corvid::CoverageSponsorship.find_by!(coverage_identifier: "cov_925_beh")
        row.assign_attributes(multiparameter(2026, 6, 31))
        refute row.valid?, "2026-06-31 must not be accepted because it rolls into the stored 2026-07-01"
        assert row.errors[:premium_paid_through].any?
        assert_equal :could_not_determine, row.premium_status(as_of: TODAY)
      end
    end
  end

  test "an Array or other non-Date paid-through value is refused" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        [ [ 2026, 6, 30 ], { 1 => 2026, 2 => 6, 3 => 30 }, 2026.5, Object.new ].each do |bad|
          sponsorship = Corvid::CoverageSponsorship.new(attrs(premium_paid_through: bad))
          refute sponsorship.valid?, "#{bad.class} must be refused"
          assert sponsorship.errors[:premium_paid_through].any?, "#{bad.class} must be an error on premium_paid_through"
        end
      end
    end
  end

  test "premium_status is could_not_determine for a paid-through day outside the accepted range" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        early = Corvid::CoverageSponsorship.new(attrs(premium_paid_through: Date.new(1999, 12, 31)))
        assert_equal :could_not_determine, early.premium_status(as_of: TODAY)
        late = Corvid::CoverageSponsorship.new(attrs(premium_paid_through: TODAY + 2.years + 1.day))
        assert_equal :could_not_determine, late.premium_status(as_of: TODAY)
        edge = Corvid::CoverageSponsorship.new(attrs(premium_paid_through: TODAY + 2.years))
        assert_equal :paid_through, edge.premium_status(as_of: TODAY)
        floor = Corvid::CoverageSponsorship.new(attrs(premium_paid_through: Date.new(2000, 1, 1)))
        assert_equal :lapsed, floor.premium_status(as_of: TODAY)
      end
    end
  end

  test "premium_status is could_not_determine for a stored paid-through day outside the accepted range" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        loaded = saved_row
        loaded.update_column(:premium_paid_through, TODAY + 3.years)
        row = Corvid::CoverageSponsorship.find(loaded.id)
        assert_equal TODAY + 3.years, row.premium_paid_through
        assert_equal :could_not_determine, row.premium_status(as_of: TODAY)
      end
    end
  end

  test "premium_amount is nil while a persisted row's currency is changed in memory" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        row = saved_row
        row.currency_iso = "JPY"
        assert_nil row.premium_amount, "the stored cents must never be denominated in an unsaved currency"
        refute row.premium_amount_known?
        row.currency_iso = "USD"
        assert_equal Money.new(17_490, "USD"), row.premium_amount
      end
    end
  end

  IDENTIFIER_ATTRIBUTES = %i[
    patient_identifier coverage_identifier facility_identifier sponsoring_organization_identifier
  ].freeze
  INVISIBLE_CHARACTERS = [ "\u3164", "\u2800", "\uFE0F", "\u034F" ].freeze
  NON_ALLOWLIST_IDENTIFIERS = (
    INVISIBLE_CHARACTERS.flat_map { |c| [ c, "id_925#{c}", "#{c}id_925", "id#{c}925" ] } +
    [ "id\u00A0925", "id 925", "caf\u00E9_925", "cafe\u0301_925", "x" * 256 ]
  ).freeze

  test "identifiers outside printable ASCII or longer than 255 characters are refused without echoing the value" do
    with_tenant(TENANT) do
      IDENTIFIER_ATTRIBUTES.each do |attr|
        NON_ALLOWLIST_IDENTIFIERS.each do |bad|
          sponsorship = Corvid::CoverageSponsorship.new(attrs(attr => bad))
          refute sponsorship.valid?, "#{attr} #{bad.inspect} should be refused"
          assert sponsorship.errors[attr].any?, "#{attr} #{bad.inspect} should be an error on #{attr}"
          sponsorship.errors.full_messages.each { |message| refute_includes message, bad }
        end
      end
      NON_ALLOWLIST_IDENTIFIERS.each do |bad|
        sponsorship = Corvid::CoverageSponsorship.new(attrs.merge(tenant_identifier: bad))
        refute sponsorship.valid?, "tenant #{bad.inspect} should be refused"
        assert sponsorship.errors[:tenant_identifier].any?
        sponsorship.errors.full_messages.each { |message| refute_includes message, bad }
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end

  test "a 255-character identifier is accepted" do
    with_tenant(TENANT) do
      long = "c" * 255
      sponsorship = Corvid::CoverageSponsorship.new(
        attrs(patient_identifier: long, coverage_identifier: long, facility_identifier: long,
              sponsoring_organization_identifier: long)
      )
      assert sponsorship.save, sponsorship.errors.full_messages.inspect
      found = Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: long)
      assert_equal sponsorship.id, found.id
    end
    tenant = "t" * 255
    with_tenant(tenant) do
      assert Corvid::CoverageSponsorship.new(attrs).save
      assert_equal 1, Corvid::CoverageSponsorship.where(tenant_identifier: tenant).count
    end
  end

  test "for_coverage refuses identifiers outside the allowlist with a fixed message" do
    with_tenant(TENANT) do
      NON_ALLOWLIST_IDENTIFIERS.each do |bad|
        error = assert_raises(ArgumentError, "coverage #{bad.inspect}") do
          Corvid::CoverageSponsorship.for_coverage(tenant_identifier: TENANT, coverage_identifier: bad)
        end
        refute_includes error.message, bad
        error = assert_raises(ArgumentError, "tenant #{bad.inspect}") do
          Corvid::CoverageSponsorship.for_coverage(tenant_identifier: bad, coverage_identifier: "cov_925")
        end
        refute_includes error.message, bad
      end
    end
  end

  # -- gate round 3 regressions ------------------------------------------------------

  # Rails writes the cast copy of a String attribute, a separate mutable
  # String from the raw value the validators read. Each lambda mutates that
  # copy in place after validation.
  CAST_MUTATIONS = {
    tenant_identifier: ->(row) { row.tenant_identifier.replace("tnt_925_other") },
    coverage_identifier: ->(row) { row.coverage_identifier << "\u00a0" },
    sponsoring_organization_identifier: ->(row) { row.sponsoring_organization_identifier.replace("org_925_other") },
    patient_identifier: ->(row) { row.patient_identifier << ("z" * 400) },
    facility_identifier: ->(row) { row.facility_identifier.replace("fac_925_other") },
    sponsor_type: ->(row) { row.sponsor_type.replace("employer") },
    currency_iso: ->(row) { row.currency_iso.replace("EUR") }
  }.freeze

  def stored_rows
    Corvid::CoverageSponsorship.unscoped.order(:id).map { |row| row.attributes.except("updated_at") }
  end

  test "a cast String attribute mutated in place after validation is refused on a new row" do
    CAST_MUTATIONS.each do |attr, mutate|
      with_tenant(TENANT) do
        row = Corvid::CoverageSponsorship.new(attrs)
        assert row.valid?, row.errors.full_messages.inspect
        mutate.call(row)
        refute row.save, "#{attr} mutated in place must not save"
        assert row.errors[attr].any?, "#{attr} mutated in place must be an error on #{attr}"
      end
      assert_equal 0, Corvid::CoverageSponsorship.unscoped.count, attr.to_s
    end
  end

  test "a currency mutated in place on a new row gives no Money" do
    with_tenant(TENANT) do
      row = Corvid::CoverageSponsorship.new(attrs)
      assert_equal Money.new(17_490, "USD"), row.premium_amount
      row.currency_iso.replace("EUR")
      assert_nil row.premium_amount, "the cents must not be reported in USD while EUR would be stored"
      refute row.premium_amount_known?
    end
  end

  test "a cast String attribute mutated in place is refused on a persisted row" do
    CAST_MUTATIONS.each do |attr, mutate|
      with_tenant(TENANT) do
        travel_to(TODAY) do
          Corvid::CoverageSponsorship.unscoped.delete_all
          id = Corvid::CoverageSponsorship.create!(attrs).id
          before = stored_rows
          row = Corvid::CoverageSponsorship.find(id)
          assert row.valid?, row.errors.full_messages.inspect
          mutate.call(row)
          refute row.save, "#{attr} mutated in place must not save"
          assert row.errors[attr].any?, "#{attr} mutated in place must be an error on #{attr}"
          assert_equal before, stored_rows, attr.to_s
          assert_nil row.premium_amount if attr == :currency_iso
        end
      end
    end
  end

  test "the self and tribal organization rules read the sponsor type that will be written" do
    with_tenant(TENANT) do
      row = Corvid::CoverageSponsorship.new(attrs(sponsor_type: "self", sponsoring_organization_identifier: nil))
      assert row.valid?, row.errors.full_messages.inspect
      row.sponsor_type.replace("tribal")
      refute row.save, "a tribal sponsorship with no organization must not save"
      assert row.errors[:sponsor_type].any?
    end
    assert_equal 0, Corvid::CoverageSponsorship.unscoped.count
  end

  test "a sponsoring organization mutated into a non-identifier is refused" do
    with_tenant(TENANT) do
      row = Corvid::CoverageSponsorship.new(attrs)
      assert row.valid?, row.errors.full_messages.inspect
      row.sponsoring_organization_identifier.replace("org 925")
      refute row.save
      assert row.errors[:sponsoring_organization_identifier].any?
    end
    assert_equal 0, Corvid::CoverageSponsorship.unscoped.count
  end

  BAD_ENCODING_DATES = [
    "2026-12-3\xFF".dup.force_encoding(Encoding::UTF_8),
    "2026-12-31".encode(Encoding::UTF_16LE),
    "2026-12-31".encode(Encoding::UTF_32BE)
  ].freeze
  BAD_ENCODING_CURRENCIES = [
    "US\xFF".dup.force_encoding(Encoding::UTF_8),
    "USD".encode(Encoding::UTF_16LE),
    "US\xFF".dup.force_encoding(Encoding::ASCII_8BIT)
  ].freeze

  test "a paid-through String with a bad byte or a non-ASCII-compatible encoding is a validation error" do
    with_tenant(TENANT) do
      travel_to(TODAY) do
        BAD_ENCODING_DATES.each do |bad|
          row = Corvid::CoverageSponsorship.new(attrs(premium_paid_through: bad))
          refute row.valid?, "#{bad.encoding} #{bad.bytes.inspect} must be refused"
          assert row.errors[:premium_paid_through].any?
          assert_equal :could_not_determine, row.premium_status(as_of: TODAY)
          refute row.save
        end
        assert_equal 0, Corvid::CoverageSponsorship.count
        loaded = saved_row
        BAD_ENCODING_DATES.each do |bad|
          row = Corvid::CoverageSponsorship.find(loaded.id)
          refute row.update(premium_paid_through: bad), "#{bad.encoding} #{bad.bytes.inspect} must be refused"
          assert_equal :could_not_determine, row.premium_status(as_of: TODAY)
          assert_equal PAID_THROUGH, Corvid::CoverageSponsorship.find(loaded.id).premium_paid_through
        end
      end
    end
  end

  test "a currency String with a bad byte or a non-ASCII-compatible encoding is a validation error" do
    with_tenant(TENANT) do
      BAD_ENCODING_CURRENCIES.each do |bad|
        row = Corvid::CoverageSponsorship.new(attrs(currency_iso: bad))
        refute row.valid?, "#{bad.encoding} #{bad.bytes.inspect} must be refused"
        assert row.errors[:currency_iso].any?
        assert_nil row.premium_amount
        refute row.save
      end
      assert_equal 0, Corvid::CoverageSponsorship.count
    end
  end
end
