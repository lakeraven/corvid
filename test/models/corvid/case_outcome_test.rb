# frozen_string_literal: true

require "test_helper"

# corvid#332 (slice 1): a case records life outcomes (housed, returned to
# homelessness, ...) as append-only, codes-only rows, separate from
# Determination. The permitted codes come from the program's vocabulary in
# ProgramRegistry; an unregistered program, a program without a vocabulary, or
# a case not enrolled in the program permits nothing. Absence of outcomes is
# absence of data: an empty relation, never a default outcome. Recording an
# outcome never moves the case (re-open is later work).
class Corvid::CaseOutcomeTest < ActiveSupport::TestCase
  TENANT = "tnt_332"
  OTHER_TENANT = "tnt_332_other"
  FACILITY = "fac_332"
  STAFF = "staff_332_1"
  PROGRAM = "housing_support_332"
  OTHER_PROGRAM = "employment_support_332"
  HOUSING_CODES = %w[housed returned_to_homelessness lost_to_contact].freeze
  OUTCOME_ON = Date.new(2026, 6, 1)
  ENROLLED_ON = Date.new(2026, 1, 5)
  TABLE = "corvid_case_outcomes"

  setup do
    Corvid::ProgramRegistry.register(PROGRAM, display_name: "Housing Support", outcome_codes: HOUSING_CODES)
    Corvid::ProgramRegistry.register(OTHER_PROGRAM, display_name: "Employment Support", outcome_codes: %w[employed])
  end

  teardown do
    Corvid::ProgramRegistry.reset!
  end

  def build_case(suffix = "a", **attrs)
    Corvid::Case.create!(
      { patient_identifier: "pt_332_#{suffix}", facility_identifier: FACILITY }.merge(attrs)
    )
  end

  def enroll(kase, program_code = PROGRAM, **attrs)
    Corvid::CaseProgram.create!(
      { case: kase, program_code: program_code, facility_identifier: FACILITY,
        enrollment_date: ENROLLED_ON, enrollment_status: "active" }.merge(attrs)
    )
  end

  def enrolled_case(suffix = "a", program_code = PROGRAM)
    build_case(suffix).tap { |kase| enroll(kase, program_code) }
  end

  def build_outcome(kase, **attrs)
    Corvid::CaseOutcome.new(
      { case: kase, facility_identifier: FACILITY, program_code: PROGRAM, outcome_code: "housed",
        outcome_on: OUTCOME_ON, recorded_by_identifier: STAFF, source: "staff_entry" }.merge(attrs)
    )
  end

  def record(kase, **attrs)
    build_outcome(kase, **attrs).tap(&:save!)
  end

  def assert_refused_on(outcome, attr, message = nil)
    saved = nil
    assert_nothing_raised { saved = outcome.save }
    assert_equal false, saved, message
    assert outcome.errors[attr].any?, "#{message} expected an error on #{attr}, got #{outcome.errors.to_hash.inspect}"
  end

  # -- raw SQL helpers (no dependency on Corvid::CaseOutcome) ----------------

  def connection
    ActiveRecord::Base.connection
  end

  def raw_count
    connection.select_value("SELECT COUNT(*) FROM #{TABLE}").to_i
  end

  def raw_row(kase, overrides = {})
    now = Time.current
    { tenant_identifier: TENANT, facility_identifier: FACILITY, case_id: kase.id, program_code: PROGRAM,
      outcome_code: "housed", outcome_on: OUTCOME_ON, recorded_by_identifier: STAFF, source: "staff_entry",
      created_at: now, updated_at: now }.merge(overrides)
  end

  def raw_insert(row)
    cols = row.keys.map { |c| connection.quote_column_name(c) }.join(", ")
    vals = row.values.map { |v| connection.quote(v) }.join(", ")
    connection.exec_insert("INSERT INTO #{TABLE} (#{cols}) VALUES (#{vals})", "CaseOutcomeTest raw insert")
  end

  # Runs a raw insert inside a savepoint so the test transaction stays usable,
  # and requires the failure to be the named constraint class (a missing table
  # is PG::UndefinedTable and must not count as a rejection).
  def assert_db_rejects(pg_error_class, row)
    error = assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true) { raw_insert(row) }
    end
    assert_kind_of pg_error_class, error.cause, "expected #{pg_error_class}, got #{error.cause.class}: #{error.message}"
  end

  # -- constants and schema -------------------------------------------------

  test "source codes are exactly staff_entry and outcome_event" do
    assert_equal %w[staff_entry outcome_event], Corvid::CaseOutcome::SOURCES
  end

  test "table is corvid_case_outcomes with the pinned columns" do
    assert_equal TABLE, Corvid::CaseOutcome.table_name
    expected = %w[id tenant_identifier facility_identifier case_id program_code outcome_code outcome_on
                  recorded_by_identifier source created_at updated_at]
    assert_equal expected.sort, Corvid::CaseOutcome.column_names.sort
  end

  test "there is no free-text column, so no new PHI surface" do
    names = Corvid::CaseOutcome.column_names
    %w[notes note comment description reason text name detail token].each do |word|
      assert names.none? { |n| n.include?(word) }, "column containing #{word.inspect} found in #{names.inspect}"
    end
    string_columns = Corvid::CaseOutcome.columns.select { |c| %i[string text].include?(c.type) }.map(&:name)
    allowed = %w[tenant_identifier facility_identifier program_code outcome_code recorded_by_identifier source]
    assert_equal [], string_columns - allowed
    assert_equal :date, Corvid::CaseOutcome.columns_hash.fetch("outcome_on").type
  end

  test "required columns are NOT NULL" do
    cols = Corvid::CaseOutcome.columns_hash
    %w[tenant_identifier case_id program_code outcome_code outcome_on recorded_by_identifier source].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
  end

  test "CaseOutcome is its own table and not a kind of Determination" do
    assert_equal "corvid_case_outcomes", Corvid::CaseOutcome.table_name
    refute Corvid::CaseOutcome <= Corvid::Determination, "CaseOutcome must not inherit from Determination"
    refute_equal Corvid::Determination.table_name, Corvid::CaseOutcome.table_name
    refute_includes Corvid::Determination.column_names, "outcome_code"
  end

  # -- tenant scoping -----------------------------------------------------------

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::CaseOutcome.first }
  end

  test "outcomes take the current tenant when none is given" do
    with_tenant(TENANT) do
      assert_equal TENANT, record(enrolled_case).reload.tenant_identifier
    end
  end

  test "another tenant's outcomes are invisible" do
    with_tenant(TENANT) { record(enrolled_case("iso")) }

    with_tenant(OTHER_TENANT) do
      assert_equal 0, Corvid::CaseOutcome.count
      assert_empty Corvid::CaseOutcome.all.to_a
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::CaseOutcome.count }
  end

  test "a case from another tenant is refused on case and reveals nothing about it" do
    foreign = nil
    with_tenant(OTHER_TENANT) { foreign = enrolled_case("foreign") }

    with_tenant(TENANT) do
      outcome = build_outcome(foreign)
      assert_refused_on(outcome, :case)
      text = outcome.errors.full_messages.join(" ")
      [ OTHER_TENANT, "pt_332_foreign", foreign.id.to_s ].each do |leak|
        refute_includes text, leak, "error must not reveal #{leak.inspect}"
      end

      by_foreign_id = build_outcome(nil)
      by_foreign_id.case_id = foreign.id
      by_missing_id = build_outcome(nil)
      by_missing_id.case_id = foreign.id + 100_000
      refute by_foreign_id.valid?
      refute by_missing_id.valid?
      assert by_foreign_id.errors[:case].any?
      assert_equal by_missing_id.errors.to_hash, by_foreign_id.errors.to_hash,
                   "a foreign case id must look the same as a missing one"
      assert_equal 0, Corvid::CaseOutcome.count
    end
    with_tenant(OTHER_TENANT) { assert_equal 0, Corvid::CaseOutcome.count }
  end

  test "an outcome needs a case" do
    with_tenant(TENANT) do
      assert_refused_on(build_outcome(nil), :case)
    end
  end

  # -- program enrollment -------------------------------------------------------

  test "program_code is required" do
    with_tenant(TENANT) do
      kase = enrolled_case
      [ nil, "", "   " ].each do |blank|
        assert_refused_on(build_outcome(kase, program_code: blank), :program_code, "program_code #{blank.inspect}")
      end
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  test "a case not enrolled in the program is refused" do
    with_tenant(TENANT) do
      kase = build_case("unenrolled")
      assert_refused_on(build_outcome(kase), :program_code)

      enroll(kase, OTHER_PROGRAM)
      assert_refused_on(build_outcome(kase), :program_code, "enrolled in a different program only")
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  test "another case's enrollment in the program does not count" do
    with_tenant(TENANT) do
      enrolled_case("enrolled_sibling")
      kase = build_case("bare_sibling")
      assert_refused_on(build_outcome(kase), :program_code)
    end
  end

  test "an enrollment in any status permits recording" do
    with_tenant(TENANT) do
      %w[active inactive pending terminated].each do |status|
        kase = build_case("status_#{status}")
        enroll(kase, PROGRAM, enrollment_status: status)
        assert record(kase).persisted?, "enrollment_status #{status} should permit an outcome"
      end
      assert_equal 4, Corvid::CaseOutcome.count
    end
  end

  test "an enrollment row carrying another tenant's identifier does not count" do
    with_tenant(TENANT) do
      kase = build_case("enrol_xt")
      enrollment = enroll(kase)
      connection.exec_update(
        "UPDATE corvid_case_programs SET tenant_identifier = #{connection.quote(OTHER_TENANT)} " \
        "WHERE id = #{connection.quote(enrollment.id)}"
      )
      assert_refused_on(build_outcome(kase), :program_code)
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  # -- outcome vocabulary ---------------------------------------------------------

  test "records an outcome with every pinned field" do
    with_tenant(TENANT) do
      kase = enrolled_case
      outcome = record(kase, outcome_code: "returned_to_homelessness", source: "outcome_event")

      outcome.reload
      assert_equal TENANT, outcome.tenant_identifier
      assert_equal FACILITY, outcome.facility_identifier
      assert_equal kase.id, outcome.case_id
      assert_equal PROGRAM, outcome.program_code
      assert_equal "returned_to_homelessness", outcome.outcome_code
      assert_equal OUTCOME_ON, outcome.outcome_on
      assert_equal STAFF, outcome.recorded_by_identifier
      assert_equal "outcome_event", outcome.source
    end
  end

  test "every code in the program vocabulary is accepted" do
    with_tenant(TENANT) do
      kase = enrolled_case
      HOUSING_CODES.each { |code| assert record(kase, outcome_code: code).persisted?, code }
      assert_equal 3, Corvid::CaseOutcome.count
    end
  end

  test "there is no default outcome code" do
    with_tenant(TENANT) do
      kase = enrolled_case
      outcome = Corvid::CaseOutcome.new(
        case: kase, program_code: PROGRAM, outcome_on: OUTCOME_ON, recorded_by_identifier: STAFF, source: "staff_entry"
      )
      assert_nil outcome.outcome_code
      assert_refused_on(outcome, :outcome_code)
      [ "", "   " ].each do |blank|
        assert_refused_on(build_outcome(kase, outcome_code: blank), :outcome_code, "outcome_code #{blank.inspect}")
      end
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  test "a code outside the program vocabulary is refused" do
    with_tenant(TENANT) do
      kase = enrolled_case
      [ "employed", "Housed", "housed ", "approved", "completed_treatment" ].each do |code|
        assert_refused_on(build_outcome(kase, outcome_code: code), :outcome_code, "outcome_code #{code.inspect}")
      end
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  test "a code from another program's vocabulary is refused even when the case is in both" do
    with_tenant(TENANT) do
      kase = enrolled_case
      enroll(kase, OTHER_PROGRAM)
      assert_refused_on(build_outcome(kase, outcome_code: "employed"), :outcome_code)
      assert_refused_on(build_outcome(kase, program_code: OTHER_PROGRAM, outcome_code: "housed"), :outcome_code)
      assert record(kase, program_code: OTHER_PROGRAM, outcome_code: "employed").persisted?
      assert_equal 1, Corvid::CaseOutcome.count
    end
  end

  test "a program registered with no vocabulary refuses every outcome code" do
    with_tenant(TENANT) do
      kase = enrolled_case("tb", "tb")
      [ "housed", "completed_treatment", "lost_to_contact" ].each do |code|
        assert_refused_on(build_outcome(kase, program_code: "tb", outcome_code: code), :outcome_code, code)
      end
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  test "an unregistered program refuses every outcome code" do
    with_tenant(TENANT) do
      kase = enrolled_case
      Corvid::ProgramRegistry.reset!
      refute Corvid::ProgramRegistry.exists?(PROGRAM)

      HOUSING_CODES.each do |code|
        outcome = build_outcome(kase, outcome_code: code)
        saved = nil
        assert_nothing_raised { saved = outcome.save }
        assert_equal false, saved, "#{code} under an unregistered program should be refused"
      end
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  # -- outcome_on ---------------------------------------------------------------

  test "outcome_on accepts a Date or an ISO YYYY-MM-DD string" do
    with_tenant(TENANT) do
      kase = enrolled_case
      iso = build_outcome(kase, outcome_on: "2026-06-01")
      assert iso.valid?, iso.errors.full_messages.inspect
      assert_equal Date.new(2026, 6, 1), iso.outcome_on
      assert build_outcome(kase, outcome_on: Date.new(2026, 6, 2)).valid?
    end
  end

  test "outcome_on is required" do
    with_tenant(TENANT) do
      assert_refused_on(build_outcome(enrolled_case, outcome_on: nil), :outcome_on)
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  test "ambiguous impossible and non-date strings are refused for outcome_on" do
    with_tenant(TENANT) do
      kase = enrolled_case
      [ "06/01/2026", "2026-02-30", "tomorrow", "2026-6-1", "2026-06-01T10:00:00", "", "   " ].each do |bad|
        assert_refused_on(build_outcome(kase, outcome_on: bad), :outcome_on, "outcome_on #{bad.inspect}")
      end
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  test "Integer Time DateTime and other non-Date values are refused for outcome_on" do
    with_tenant(TENANT) do
      kase = enrolled_case
      [ 20_260_601, Time.utc(2026, 6, 1, 12), Time.zone.local(2026, 6, 1, 9), DateTime.new(2026, 6, 1, 12),
        true, [] ].each do |bad|
        assert_refused_on(build_outcome(kase, outcome_on: bad), :outcome_on, "outcome_on #{bad.class}")
      end
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  test "outcome_on after Date.current is refused and Date.current is accepted" do
    with_tenant(TENANT) do
      kase = enrolled_case
      assert_refused_on(build_outcome(kase, outcome_on: Date.current + 1), :outcome_on, "tomorrow")
      assert_refused_on(build_outcome(kase, outcome_on: (Date.current + 1).iso8601), :outcome_on, "tomorrow ISO")
      assert_refused_on(build_outcome(kase, outcome_on: Date.current + 365), :outcome_on, "next year")
      assert record(kase, outcome_on: Date.current).persisted?
      assert_equal 1, Corvid::CaseOutcome.count
    end
  end

  test "the future limit follows the clock" do
    with_tenant(TENANT) do
      kase = enrolled_case
      travel_to(Time.zone.local(2026, 6, 10, 12)) do
        assert_refused_on(build_outcome(kase, outcome_on: Date.new(2026, 6, 11)), :outcome_on)
        assert build_outcome(kase, outcome_on: Date.new(2026, 6, 10)).valid?
      end
    end
  end

  test "outcome_on before 2000-01-01 is refused and 2000-01-01 is accepted" do
    with_tenant(TENANT) do
      kase = enrolled_case
      assert_refused_on(build_outcome(kase, outcome_on: Date.new(1999, 12, 31)), :outcome_on)
      assert_refused_on(build_outcome(kase, outcome_on: "1999-12-31"), :outcome_on)
      assert record(kase, outcome_on: Date.new(2000, 1, 1)).persisted?
    end
  end

  # -- recorded_by_identifier and source ----------------------------------------

  test "an outcome without a recording staff identifier is refused" do
    with_tenant(TENANT) do
      kase = enrolled_case
      [ nil, "", "   " ].each do |blank|
        assert_refused_on(build_outcome(kase, recorded_by_identifier: blank), :recorded_by_identifier, blank.inspect)
      end
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  test "every source is accepted" do
    with_tenant(TENANT) do
      kase = enrolled_case
      Corvid::CaseOutcome::SOURCES.each { |source| assert record(kase, source: source).persisted?, source }
    end
  end

  test "an unknown or missing source is refused and there is no default source" do
    with_tenant(TENANT) do
      kase = enrolled_case
      assert_nil Corvid::CaseOutcome.new.source
      [ nil, "", "carrier_pigeon", "STAFF_ENTRY" ].each do |bad|
        assert_refused_on(build_outcome(kase, source: bad), :source, "source #{bad.inspect}")
      end
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  # -- append-only ----------------------------------------------------------------

  test "a recorded outcome cannot be updated" do
    with_tenant(TENANT) do
      outcome = record(enrolled_case, outcome_code: "housed")

      assert_equal false, outcome.update(outcome_code: "lost_to_contact"), "update should return false"
      assert_raises(ActiveRecord::ActiveRecordError) { outcome.update!(source: "outcome_event") }
      outcome.outcome_on = Date.new(2026, 5, 1)
      assert_equal false, outcome.save, "save should return false"
      assert_raises(ActiveRecord::ActiveRecordError) { outcome.update!(recorded_by_identifier: "staff_332_2") }

      row = connection.select_one("SELECT outcome_code, source, outcome_on, recorded_by_identifier FROM #{TABLE} " \
                                  "WHERE id = #{connection.quote(outcome.id)}")
      assert_equal "housed", row["outcome_code"]
      assert_equal "staff_entry", row["source"]
      assert_equal OUTCOME_ON, Date.parse(row["outcome_on"].to_s)
      assert_equal STAFF, row["recorded_by_identifier"]
    end
  end

  test "a recorded outcome cannot be destroyed" do
    with_tenant(TENANT) do
      outcome = record(enrolled_case)

      assert_equal false, outcome.destroy
      assert_raises(ActiveRecord::ActiveRecordError) { outcome.destroy! }
      assert Corvid::CaseOutcome.exists?(outcome.id)
      assert_equal 1, raw_count
    end
  end

  # -- the case is untouched ------------------------------------------------------

  test "recording an outcome changes neither the case nor its enrollments" do
    with_tenant(TENANT) do
      kase = build_case("untouched", status: "closed")
      kase.close!(reason: "Synthetic closure for spec setup")
      enrollment = enroll(kase, PROGRAM, enrollment_status: "terminated", disenrollment_date: Date.new(2026, 3, 1))
      case_before = kase.reload.attributes
      enrollment_before = enrollment.reload.attributes

      record(kase, outcome_code: "returned_to_homelessness", source: "outcome_event")
      record(kase, outcome_code: "housed", outcome_on: OUTCOME_ON + 1)

      assert_equal case_before, kase.reload.attributes
      assert_equal enrollment_before, enrollment.reload.attributes
      assert_equal "closed", kase.lifecycle_status
      assert_equal "closed", kase.status
      assert_equal 1, kase.case_programs.count
    end
  end

  # -- database constraints (raw SQL, bypass the model) ----------------------------

  test "the database accepts a valid raw row so the constraint tests are not vacuous" do
    with_tenant(TENANT) do
      kase = build_case("raw_ok")
      raw_insert(raw_row(kase))
      raw_insert(raw_row(kase, source: "outcome_event", facility_identifier: nil))
      assert_equal 2, raw_count
    end
  end

  test "the database rejects NULL in every required column" do
    with_tenant(TENANT) do
      kase = build_case("raw_null")
      %i[tenant_identifier case_id program_code outcome_code outcome_on recorded_by_identifier source].each do |col|
        assert_db_rejects(PG::NotNullViolation, raw_row(kase, col => nil))
      end
      assert_equal 0, raw_count
    end
  end

  test "the database rejects a source outside the two codes" do
    with_tenant(TENANT) do
      kase = build_case("raw_source")
      [ "carrier_pigeon", "", "STAFF_ENTRY" ].each do |bad|
        assert_db_rejects(PG::CheckViolation, raw_row(kase, source: bad))
      end
      assert_equal 0, raw_count
    end
  end

  test "the database rejects blank or whitespace-only codes and recorder" do
    with_tenant(TENANT) do
      kase = build_case("raw_blank")
      %i[outcome_code program_code recorded_by_identifier].each do |col|
        [ "", "   " ].each do |blank|
          assert_db_rejects(PG::CheckViolation, raw_row(kase, col => blank))
        end
      end
      assert_equal 0, raw_count
    end
  end

  test "the database rejects a case_id with no case" do
    with_tenant(TENANT) do
      kase = build_case("raw_fk")
      assert_db_rejects(PG::ForeignKeyViolation, raw_row(kase, case_id: kase.id + 100_000))
      assert_equal 0, raw_count
    end
  end

  # -- reads ------------------------------------------------------------------------

  test "for_case orders by outcome_on then id" do
    with_tenant(TENANT) do
      kase = enrolled_case
      late = record(kase, outcome_on: Date.new(2026, 6, 3))
      early = record(kase, outcome_on: Date.new(2026, 6, 1), outcome_code: "lost_to_contact")
      tie_first = record(kase, outcome_on: Date.new(2026, 6, 2))
      tie_second = record(kase, outcome_on: Date.new(2026, 6, 2), outcome_code: "returned_to_homelessness")

      assert_equal [ early.id, tie_first.id, tie_second.id, late.id ], Corvid::CaseOutcome.for_case(kase).pluck(:id)
      assert_operator tie_second.id, :>, tie_first.id
    end
  end

  test "for_case returns only that case's outcomes" do
    with_tenant(TENANT) do
      one = enrolled_case("one")
      two = enrolled_case("two")
      mine = record(one)
      record(two)

      assert_equal [ mine.id ], Corvid::CaseOutcome.for_case(one).pluck(:id)
    end
  end

  test "for_case filters explicitly by the case's tenant" do
    kase = nil
    with_tenant(TENANT) do
      kase = enrolled_case("explicit")
      record(kase)
      # A row that names this case but carries another tenant's identifier.
      raw_insert(raw_row(kase, tenant_identifier: OTHER_TENANT, outcome_code: "lost_to_contact"))
      assert_equal [ "housed" ], Corvid::CaseOutcome.for_case(kase).pluck(:outcome_code)
    end

    with_tenant(OTHER_TENANT) do
      assert_empty Corvid::CaseOutcome.for_case(kase).to_a,
                   "a row whose tenant differs from the case's must never surface"
    end
  end

  test "a case with no outcomes returns an empty relation" do
    with_tenant(TENANT) do
      kase = enrolled_case("none")
      result = Corvid::CaseOutcome.for_case(kase)
      assert_kind_of ActiveRecord::Relation, result
      assert_empty result.to_a
      assert_equal 0, result.count
      assert_nil result.first
    end
  end

  test "for_case(nil) raises ArgumentError" do
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::CaseOutcome.for_case(nil) }
    end
  end

  # -- PHI --------------------------------------------------------------------------

  test "inspect omits the outcome code and the outcome date" do
    with_tenant(TENANT) do
      outcome = record(enrolled_case("insp"), outcome_code: "returned_to_homelessness", outcome_on: Date.new(2026, 4, 17))
      text = outcome.inspect
      refute_includes text, "returned_to_homelessness"
      refute_includes text, "2026-04-17"

      filtered = Corvid::CaseOutcome.filter_attributes.map(&:to_s)
      assert_includes filtered, "outcome_code"
      assert_includes filtered, "outcome_on"
    end
  end
end
