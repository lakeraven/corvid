# frozen_string_literal: true

require "test_helper"

# corvid#410 (slice 1): append-only Medicaid renewal/redetermination dates per member,
# tenant-scoped, codes only. Nil renewal_due_on means unknown — never "not due".
class Corvid::MedicaidRenewalTest < ActiveSupport::TestCase
  TENANT = "tnt_410"
  OTHER_TENANT = "tnt_410_other"
  FACILITY = "fac_410"
  FACILITY_B = "fac_410_b"
  AS_OF = Date.new(2026, 6, 1)

  def build_renewal(**attrs)
    Corvid::MedicaidRenewal.new(
      {
        patient_identifier: "pt_410_a",
        facility_identifier: FACILITY,
        source: "eligibility_response",
        as_of_on: AS_OF,
        renewal_due_on: Date.new(2026, 9, 1)
      }.merge(attrs)
    )
  end

  def record(**attrs)
    build_renewal(**attrs).tap(&:save!)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(overrides = {})
    {
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      patient_identifier: "pt_410_raw",
      source: "state_case_data",
      as_of_on: AS_OF,
      renewal_due_on: Date.new(2026, 8, 1)
    }.merge(overrides)
  end

  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  # Ruby Date can carry a fractional day (deprecated); parsing must refuse it.
  def fractional_calendar_day(base = Date.new(2026, 6, 15), fraction: Rational(1, 2))
    base + fraction
  end

  FRACTIONAL_DAY_PARTS = [ Rational(1, 2), Rational(1, 86_400) ].freeze

  # -- constants and schema -------------------------------------------------

  test "source codes are exactly the issue's code list" do
    assert_equal %w[eligibility_response state_case_data staff_entry], Corvid::MedicaidRenewal::SOURCES
  end

  test "table is corvid_medicaid_renewals with the pinned columns" do
    assert_equal "corvid_medicaid_renewals", Corvid::MedicaidRenewal.table_name
    expected = %w[
      id tenant_identifier facility_identifier patient_identifier renewal_due_on
      source as_of_on created_at updated_at
    ]
    assert_equal expected.sort, Corvid::MedicaidRenewal.column_names.sort
  end

  test "there is no free-text column, so no new PHI surface" do
    names = Corvid::MedicaidRenewal.column_names
    forbidden = %w[notes note reason rationale name comment description detail text]
    forbidden.each do |word|
      assert names.none? { |n| n.include?(word) }, "column containing #{word.inspect} found in #{names.inspect}"
    end
    string_columns = Corvid::MedicaidRenewal.columns.select { |c| %i[string text].include?(c.type) }.map(&:name)
    allowed = %w[tenant_identifier facility_identifier patient_identifier source]
    assert_equal [], string_columns - allowed
  end

  test "required columns are NOT NULL and facility_identifier and renewal_due_on are nullable" do
    cols = Corvid::MedicaidRenewal.columns_hash
    %w[tenant_identifier patient_identifier source as_of_on].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    %w[facility_identifier renewal_due_on].each do |c|
      assert_equal true, cols.fetch(c).null, "#{c} should be nullable"
    end
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::MedicaidRenewal.first
    end
  end

  # -- recording ------------------------------------------------------------

  test "records a renewal with source, as-of date and optional due date" do
    with_tenant(TENANT) do
      renewal = record(
        patient_identifier: "pt_410_rec",
        source: "staff_entry",
        as_of_on: Date.new(2026, 5, 15),
        renewal_due_on: Date.new(2026, 11, 1)
      )
      renewal.reload
      assert_equal TENANT, renewal.tenant_identifier
      assert_equal FACILITY, renewal.facility_identifier
      assert_equal "pt_410_rec", renewal.patient_identifier
      assert_equal "staff_entry", renewal.source
      assert_equal Date.new(2026, 5, 15), renewal.as_of_on
      assert_equal Date.new(2026, 11, 1), renewal.renewal_due_on
    end
  end

  test "every source code is accepted" do
    with_tenant(TENANT) do
      Corvid::MedicaidRenewal::SOURCES.each_with_index do |source, i|
        assert record(patient_identifier: "pt_410_src_#{i}", source: source).persisted?
      end
    end
  end

  test "an unknown source is invalid and not saved" do
    with_tenant(TENANT) do
      renewal = build_renewal(source: "carrier_pigeon")
      refute renewal.save
      assert renewal.errors[:source].any?
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "source as_of_on and patient_identifier are required" do
    with_tenant(TENANT) do
      %i[source as_of_on patient_identifier].each do |attr|
        renewal = build_renewal(attr => nil)
        refute renewal.save, "#{attr} nil should be refused"
        assert renewal.errors[attr].any?
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "a whitespace-only patient_identifier is refused and nothing is saved" do
    with_tenant(TENANT) do
      [ "", "   " ].each do |blank|
        renewal = build_renewal(patient_identifier: blank)
        refute renewal.save, "blank #{blank.inspect} should be refused"
        assert renewal.errors[:patient_identifier].any?
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "nil renewal_due_on is stored as unknown" do
    with_tenant(TENANT) do
      renewal = record(patient_identifier: "pt_410_nil_due", renewal_due_on: nil)
      renewal.reload
      assert_nil renewal.renewal_due_on
      refute renewal.renewal_date_known?
    end
  end

  test "renewal_date_known? is true only when renewal_due_on is present" do
    with_tenant(TENANT) do
      dated = record(patient_identifier: "pt_410_known")
      assert dated.renewal_date_known?

      unknown = record(patient_identifier: "pt_410_unk", renewal_due_on: nil, as_of_on: Date.new(2026, 6, 2))
      refute unknown.renewal_date_known?
    end
  end

  test "facility_identifier may be nil" do
    with_tenant(TENANT) do
      renewal = record(patient_identifier: "pt_410_no_fac", facility_identifier: nil)
      assert_nil renewal.facility_identifier
    end
  end

  # -- database constraints (bypass model validation) -----------------------

  test "the database rejects an unknown source" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::MedicaidRenewal.insert_all([ raw_row(source: "carrier_pigeon") ]) }
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "the database rejects a whitespace-only patient_identifier" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::MedicaidRenewal.insert_all([ raw_row(patient_identifier: "   ") ]) }
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "the database rejects a missing tenant identifier" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::MedicaidRenewal.unscoped.insert_all([ raw_row(tenant_identifier: nil) ])
      end
      assert_equal 0, Corvid::MedicaidRenewal.unscoped.count
    end
  end

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      Corvid::MedicaidRenewal.insert_all([ raw_row ])
      assert_equal 1, Corvid::MedicaidRenewal.count
    end
  end

  test "the database rejects as_of_on renewal_due_on and facility_identifier outside pinned rules" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::MedicaidRenewal.insert_all([ raw_row(as_of_on: Date.new(1999, 12, 31)) ]) }
      assert_db_rejects { Corvid::MedicaidRenewal.insert_all([ raw_row(renewal_due_on: Date.new(1999, 12, 31)) ]) }
      assert_db_rejects do
        Corvid::MedicaidRenewal.insert_all([
          raw_row(
            as_of_on: Date.new(2026, 6, 1),
            renewal_due_on: Date.new(2028, 6, 2)
          )
        ])
      end
      assert_db_rejects { Corvid::MedicaidRenewal.insert_all([ raw_row(facility_identifier: "   ") ]) }
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "the database accepts renewal due exactly two years after as_of_on and a nil renewal_due_on" do
    with_tenant(TENANT) do
      as_of = Date.new(2026, 6, 1)
      Corvid::MedicaidRenewal.insert_all([
        raw_row(
          patient_identifier: "pt_410_db_span_edge",
          as_of_on: as_of,
          renewal_due_on: as_of + 2.years
        )
      ])
      Corvid::MedicaidRenewal.insert_all([
        raw_row(patient_identifier: "pt_410_db_nil_due", renewal_due_on: nil)
      ])
      assert_equal 2, Corvid::MedicaidRenewal.count
    end
  end

  test "a blank or whitespace-only facility_identifier is refused and nil stays allowed" do
    with_tenant(TENANT) do
      [ "", "  " ].each do |blank|
        renewal = build_renewal(patient_identifier: "pt_410_fac_blank_#{blank.length}", facility_identifier: blank)
        refute renewal.save, "facility #{blank.inspect} should be refused"
        assert renewal.errors[:facility_identifier].any?
      end
      assert record(patient_identifier: "pt_410_fac_nil_ok", facility_identifier: nil).persisted?
      assert_equal 1, Corvid::MedicaidRenewal.count
    end
  end

  test "patient_identifier must be a String not an integer symbol or array" do
    with_tenant(TENANT) do
      [
        [ 123, "123" ],
        [ :pt_410_sym, "pt_410_sym" ],
        [ [ "pt_410_x" ], "[\"pt_410_x\"]" ]
      ].each do |bad, string_form|
        renewal = build_renewal(patient_identifier: bad)
        refute renewal.save, "#{bad.inspect} should be refused"
        assert renewal.errors[:patient_identifier].any?
        refute Corvid::MedicaidRenewal.exists?(patient_identifier: string_form)
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "latest_per_patient is not part of the public model API" do
    refute Corvid::MedicaidRenewal.respond_to?(:latest_per_patient)
  end

  # -- date inputs fail closed ----------------------------------------------

  test "calendar_date returns nil for a Date with a fractional day" do
    FRACTIONAL_DAY_PARTS.each do |fraction|
      fractional = fractional_calendar_day(fraction: fraction)
      assert_instance_of ::Date, fractional
      assert_predicate fractional.day_fraction, :nonzero?
      assert_nil Corvid::MedicaidRenewal.calendar_date(fractional)
    end
  end

  test "a fractional as_of_on is refused and nothing is saved" do
    with_tenant(TENANT) do
      FRACTIONAL_DAY_PARTS.each do |fraction|
        fractional = fractional_calendar_day(fraction: fraction)
        renewal = build_renewal(patient_identifier: "pt_410_frac_asof_#{fraction}", as_of_on: fractional)
        refute renewal.valid?, fraction.inspect
        assert renewal.errors[:as_of_on].any?
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "a fractional renewal_due_on is refused and nothing is saved" do
    with_tenant(TENANT) do
      FRACTIONAL_DAY_PARTS.each do |fraction|
        fractional = fractional_calendar_day(Date.new(2026, 9, 1), fraction: fraction)
        renewal = build_renewal(patient_identifier: "pt_410_frac_due_#{fraction}", renewal_due_on: fractional)
        refute renewal.valid?, fraction.inspect
        assert renewal.errors[:renewal_due_on].any?
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "create! raises when a date field has a fractional day and nothing is stored" do
    with_tenant(TENANT) do
      fractional_as_of = fractional_calendar_day
      assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::MedicaidRenewal.create!(
          patient_identifier: "pt_410_frac_ci",
          facility_identifier: FACILITY,
          source: "eligibility_response",
          as_of_on: fractional_as_of,
          renewal_due_on: Date.new(2026, 9, 1)
        )
      end

      fractional_due = fractional_calendar_day(Date.new(2026, 9, 1))
      assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::MedicaidRenewal.create!(
          patient_identifier: "pt_410_frac_ci_due",
          facility_identifier: FACILITY,
          source: "eligibility_response",
          as_of_on: AS_OF,
          renewal_due_on: fractional_due
        )
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "as_of_on and renewal_due_on accept Date and ISO YYYY-MM-DD strings" do
    with_tenant(TENANT) do
      iso = build_renewal(
        patient_identifier: "pt_410_iso",
        as_of_on: "2026-06-01",
        renewal_due_on: "2026-09-01"
      )
      assert iso.valid?, iso.errors.full_messages.inspect
      assert_equal Date.new(2026, 6, 1), iso.as_of_on
      assert_equal Date.new(2026, 9, 1), iso.renewal_due_on

      dates = build_renewal(
        patient_identifier: "pt_410_dates",
        as_of_on: Date.new(2026, 6, 2),
        renewal_due_on: Date.new(2026, 10, 1)
      )
      assert dates.valid?, dates.errors.full_messages.inspect
    end
  end

  test "ambiguous impossible and non-date strings are refused for date fields" do
    with_tenant(TENANT) do
      [ "03/04/2027", "2027-02-30", "2027-1-5", "not a date", "   " ].each do |bad|
        %i[as_of_on renewal_due_on].each do |attr|
          renewal = build_renewal(patient_identifier: "pt_410_bad_#{attr}", attr => bad)
          refute renewal.valid?, "#{attr} #{bad.inspect} should be refused"
          assert renewal.errors[attr].any?
        end
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "Integer Time and other non-date values are refused for date fields" do
    with_tenant(TENANT) do
      invalid = [ Time.utc(2026, 6, 1), 20_260_601, true, [] ]
      invalid.each do |value|
        renewal = build_renewal(patient_identifier: "pt_410_type", as_of_on: value)
        refute renewal.valid?, "as_of_on #{value.class} should be refused"
        assert renewal.errors[:as_of_on].any?
        saved = nil
        assert_nothing_raised { saved = renewal.save }
        assert_equal false, saved
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "as_of_on may not be in the future relative to Date.current" do
    with_tenant(TENANT) do
      travel_to(Date.new(2026, 6, 10)) do
        future = build_renewal(patient_identifier: "pt_410_future", as_of_on: Date.new(2026, 6, 11))
        refute future.valid?
        assert future.errors[:as_of_on].any?

        today = build_renewal(patient_identifier: "pt_410_today", as_of_on: Date.new(2026, 6, 10))
        assert today.valid?, today.errors.full_messages.inspect
      end
    end
  end

  test "as_of_on may not be before 2000-01-01" do
    with_tenant(TENANT) do
      early = build_renewal(patient_identifier: "pt_410_early", as_of_on: Date.new(1999, 12, 31))
      refute early.valid?
      assert early.errors[:as_of_on].any?
      floor = build_renewal(
        patient_identifier: "pt_410_floor",
        as_of_on: Date.new(2000, 1, 1),
        renewal_due_on: Date.new(2000, 6, 1)
      )
      assert floor.valid?, floor.errors.full_messages.inspect
    end
  end

  test "renewal_due_on when given may not be before 2000-01-01" do
    with_tenant(TENANT) do
      early = build_renewal(
        patient_identifier: "pt_410_due_early",
        renewal_due_on: Date.new(1999, 12, 31)
      )
      refute early.valid?
      assert early.errors[:renewal_due_on].any?
    end
  end

  test "renewal_due_on may not be more than two years after as_of_on" do
    with_tenant(TENANT) do
      as_of = Date.new(2026, 6, 1)
      too_far = build_renewal(
        patient_identifier: "pt_410_span",
        as_of_on: as_of,
        renewal_due_on: as_of + 2.years + 1.day
      )
      refute too_far.valid?
      assert too_far.errors[:renewal_due_on].any?

      edge = build_renewal(
        patient_identifier: "pt_410_span_ok",
        as_of_on: as_of,
        renewal_due_on: as_of + 2.years
      )
      assert edge.valid?, edge.errors.full_messages.inspect

      floor_span = build_renewal(
        patient_identifier: "pt_410_floor_span",
        as_of_on: Date.new(2000, 1, 1),
        renewal_due_on: Date.new(2026, 9, 1)
      )
      refute floor_span.valid?
      assert floor_span.errors[:renewal_due_on].any?
    end
  end

  # -- current record per member --------------------------------------------

  test "current_for returns the latest row by as_of_on with id tie-break" do
    with_tenant(TENANT) do
      patient = "pt_410_current"
      older = record(patient_identifier: patient, as_of_on: Date.new(2026, 5, 1), renewal_due_on: Date.new(2026, 7, 1))
      newer = record(patient_identifier: patient, as_of_on: Date.new(2026, 6, 1), renewal_due_on: Date.new(2026, 8, 1))

      assert_equal newer, Corvid::MedicaidRenewal.current_for(patient)

      tie_first = record(patient_identifier: patient, as_of_on: Date.new(2026, 6, 15), renewal_due_on: Date.new(2026, 9, 1))
      tie_second = record(patient_identifier: patient, as_of_on: Date.new(2026, 6, 15), renewal_due_on: Date.new(2026, 10, 1))
      assert_equal tie_second.id, Corvid::MedicaidRenewal.current_for(patient).id
      assert_operator tie_second.id, :>, tie_first.id
    end
  end

  test "a newer record with nil renewal_due_on supersedes an older dated record" do
    with_tenant(TENANT) do
      patient = "pt_410_super"
      record(patient_identifier: patient, as_of_on: Date.new(2026, 4, 1), renewal_due_on: Date.new(2026, 5, 1))
      unknown = record(patient_identifier: patient, as_of_on: Date.new(2026, 5, 1), renewal_due_on: nil)

      current = Corvid::MedicaidRenewal.current_for(patient)
      assert_equal unknown.id, current.id
      refute current.renewal_date_known?
    end
  end

  test "current_for returns nil when the member has no renewal row" do
    with_tenant(TENANT) do
      assert_nil Corvid::MedicaidRenewal.current_for("pt_410_missing")
    end
  end

  # -- append-only ------------------------------------------------------------

  test "a recorded renewal cannot be updated" do
    with_tenant(TENANT) do
      renewal = record(patient_identifier: "pt_410_imm", renewal_due_on: Date.new(2026, 7, 1))

      assert refused? { renewal.update(renewal_due_on: Date.new(2026, 8, 1)) }
      assert refused? { renewal.update!(source: "staff_entry") }
      renewal.source = "staff_entry"
      assert refused? { renewal.save }

      fresh = Corvid::MedicaidRenewal.find(renewal.id)
      assert_equal "eligibility_response", fresh.source
      assert_equal Date.new(2026, 7, 1), fresh.renewal_due_on
    end
  end

  test "a recorded renewal cannot be destroyed" do
    with_tenant(TENANT) do
      renewal = record(patient_identifier: "pt_410_no_del")

      assert refused? { renewal.destroy }
      assert refused? { renewal.destroy! }
      assert Corvid::MedicaidRenewal.exists?(renewal.id)
    end
  end

  # -- PHI filtered from inspect --------------------------------------------

  test "inspect omits patient_identifier and renewal due date" do
    with_tenant(TENANT) do
      patient = "pt_410_insp"
      due = Date.new(2026, 12, 25)
      renewal = record(patient_identifier: patient, renewal_due_on: due)
      text = renewal.inspect
      refute_includes text, patient
      refute_includes text, due.iso8601
      refute_includes text, "2026-12-25"
    end
  end

  # -- tenant isolation -------------------------------------------------------

  test "another tenant's renewals are invisible" do
    with_tenant(TENANT) { record(patient_identifier: "pt_410_iso_a") }

    with_tenant(OTHER_TENANT) do
      assert_equal 0, Corvid::MedicaidRenewal.count
      assert_empty Corvid::MedicaidRenewal.all.to_a
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::MedicaidRenewal.count }
  end

  test "renewals take the current tenant when none is given" do
    with_tenant(TENANT) do
      assert_equal TENANT, record(patient_identifier: "pt_410_tenant").tenant_identifier
    end
  end

  # -- corvid#410 amendment 4 (gate round 2) ----------------------------------

  test "facility_identifier must be nil or a trimmed non-blank String not other types or padding" do
    with_tenant(TENANT) do
      [
        5,
        :fac_410_sym,
        [ "fac_410" ],
        true,
        " fac_410 ",
        "fac_410\n"
      ].each_with_index do |bad, i|
        renewal = build_renewal(
          patient_identifier: "pt_410_fac_bad_#{i}",
          facility_identifier: bad
        )
        refute renewal.save, "#{bad.inspect} should be refused"
        assert renewal.errors[:facility_identifier].any?
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "non-Gregorian calendar Date is refused for as_of_on and renewal_due_on" do
    with_tenant(TENANT) do
      julian_as_of = Date.new(2026, 6, 1, Date::JULIAN)
      julian_due = Date.new(2026, 9, 1, Date::JULIAN)

      {
        as_of_on: julian_as_of,
        renewal_due_on: julian_due
      }.each do |attr, value|
        renewal = build_renewal(patient_identifier: "pt_410_jul_#{attr}", attr => value)
        saved = nil
        assert_nothing_raised { saved = renewal.save }
        assert_equal false, saved
        assert renewal.errors[attr].any?
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "SQL bind logs filter patient_identifier and renewal_due_on" do
    with_tenant(TENANT) do
      patient = "pt_410_log"
      due = Date.new(2026, 10, 7)
      filtered = ActiveRecord::Base.filter_attributes.map(&:to_s)
      assert_includes filtered, "patient_identifier"
      assert_includes filtered, "renewal_due_on"

      log_io = StringIO.new
      original_logger = ActiveRecord::Base.logger
      capture = ActiveSupport::Logger.new(log_io)
      capture.level = Logger::DEBUG
      ActiveRecord::Base.logger = capture
      begin
        record(patient_identifier: patient, renewal_due_on: due, as_of_on: Date.new(2026, 6, 1))
        Corvid::MedicaidRenewal.current_for(patient)
      ensure
        ActiveRecord::Base.logger = original_logger
      end

      log_text = log_io.string
      assert_includes log_text, "[FILTERED]"
      refute_includes log_text, patient
      refute_includes log_text, due.iso8601
      refute_includes log_text, "2026-10-07"
    end
  end

  test "leap-day as_of_on accepts renewal_due_on on 2026-02-28 and refuses 2026-03-01 in model and database" do
    with_tenant(TENANT) do
      as_of = Date.new(2024, 2, 29)
      ok_due = Date.new(2026, 2, 28)
      bad_due = Date.new(2026, 3, 1)

      ok = build_renewal(
        patient_identifier: "pt_410_leap_ok",
        as_of_on: as_of,
        renewal_due_on: ok_due
      )
      assert ok.valid?, ok.errors.full_messages.inspect
      assert ok.save

      bad = build_renewal(
        patient_identifier: "pt_410_leap_bad",
        as_of_on: as_of,
        renewal_due_on: bad_due
      )
      refute bad.valid?
      assert bad.errors[:renewal_due_on].any?

      Corvid::MedicaidRenewal.insert_all([
        raw_row(patient_identifier: "pt_410_db_leap_ok", as_of_on: as_of, renewal_due_on: ok_due)
      ])
      assert_db_rejects do
        Corvid::MedicaidRenewal.insert_all([
          raw_row(patient_identifier: "pt_410_db_leap_bad", as_of_on: as_of, renewal_due_on: bad_due)
        ])
      end
    end
  end

  # -- corvid#410 amendment 5 (gate round 3) --------------------------------

  test "patient_identifier must equal its own strip not padding or surrounding whitespace" do
    with_tenant(TENANT) do
      [
        " pt_410_pad ",
        "pt_410_pad\n",
        "\tpt_410_pad"
      ].each do |padded|
        renewal = build_renewal(patient_identifier: padded)
        refute renewal.save, "#{padded.inspect} should be refused"
        assert renewal.errors[:patient_identifier].any?
      end
      assert_equal 0, Corvid::MedicaidRenewal.count
    end
  end

  test "current_for raises ArgumentError for a non-String patient_identifier" do
    with_tenant(TENANT) do
      [ 123, :pt_410_sym, [ "pt_410_a" ], nil ].each do |bad|
        assert_raises(ArgumentError) { Corvid::MedicaidRenewal.current_for(bad) }
      end
    end
  end

  test "ArgumentError from current_for does not echo the caller's value" do
    with_tenant(TENANT) do
      sym = :pt_410_sym
      err = assert_raises(ArgumentError) { Corvid::MedicaidRenewal.current_for(sym) }
      refute_includes err.message, "pt_410_sym"

      err = assert_raises(ArgumentError) { Corvid::MedicaidRenewal.current_for(123) }
      refute_includes err.message, "123"

      err = assert_raises(ArgumentError) { Corvid::MedicaidRenewal.current_for([ "pt_410_a" ]) }
      refute_includes err.message, "pt_410_a"
    end
  end
end
