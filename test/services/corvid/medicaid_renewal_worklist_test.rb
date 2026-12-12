# frozen_string_literal: true

require "test_helper"
require "pp"

# corvid#410 (slice 1): renewal-risk worklist from each member's current Medicaid renewal
# row. Nil renewal_due_on is undetermined (could not determine), never silently excluded
# as "not due". Members with no row are not invented.
class Corvid::MedicaidRenewalWorklistTest < ActiveSupport::TestCase
  TENANT = "tnt_410"
  OTHER_TENANT = "tnt_410_other"
  FACILITY = "fac_410"
  FACILITY_B = "fac_410_b"
  AS_OF = Date.new(2026, 6, 15)
  WINDOW = 30

  def record(patient:, renewal_due_on:, as_of_on: AS_OF, source: "eligibility_response",
             facility: FACILITY, **extra)
    Corvid::MedicaidRenewal.create!(
      {
        patient_identifier: patient,
        facility_identifier: facility,
        source: source,
        as_of_on: as_of_on,
        renewal_due_on: renewal_due_on
      }.merge(extra)
    )
  end

  def worklist(as_of: AS_OF, window_days: WINDOW, facility_identifier: nil)
    Corvid::MedicaidRenewalWorklist.new(as_of: as_of, window_days: window_days, facility_identifier: facility_identifier)
  end

  # Ruby Date can carry a fractional day (deprecated); constructors must refuse it.
  def fractional_calendar_day(base = Date.new(2026, 6, 15), fraction: Rational(1, 2))
    base + fraction
  end

  # -- constructor validation -----------------------------------------------

  test "as_of must be a Date" do
    [ Time.utc(2026, 6, 15), "2026-06-15", nil ].each do |bad|
      assert_raises(ArgumentError) { worklist(as_of: bad) }
    end
  end

  test "window_days must be an Integer from 1 through 365" do
    [ 0, -1, 366, 30.0, "30", nil ].each do |bad|
      assert_raises(ArgumentError) { worklist(window_days: bad) }
    end
  end

  test "ArgumentError for as_of does not echo the caller's value" do
    bad_as_of = "not-a-calendar-date"
    err = assert_raises(ArgumentError) { worklist(as_of: bad_as_of) }
    refute_includes err.message, bad_as_of
  end

  test "as_of with a fractional day raises ArgumentError at construction" do
    assert_nothing_raised { worklist(as_of: Date.new(2026, 6, 15)) }

    [ Rational(1, 2), Rational(1, 86_400) ].each do |fraction|
      fractional = fractional_calendar_day(fraction: fraction)
      assert_instance_of ::Date, fractional
      assert_predicate fractional.day_fraction, :nonzero?
      assert_raises(ArgumentError) { worklist(as_of: fractional) }
    end
  end

  test "ArgumentError for fractional as_of does not echo the caller's value" do
    fractional = fractional_calendar_day
    err = assert_raises(ArgumentError) { worklist(as_of: fractional) }
    refute_includes err.message, fractional.to_s
    refute_includes err.message, "0.5"
  end

  test "ArgumentError for window_days does not echo the caller's value" do
    bad_window = 9_999
    err = assert_raises(ArgumentError) { worklist(window_days: bad_window) }
    refute_includes err.message, bad_window.to_s
  end

  test "facility_identifier must be nil or a non-blank String at construction" do
    [ "", "  ", [], [ FACILITY ], 0, false, :fac_410 ].each do |bad|
      assert_raises(ArgumentError) { worklist(facility_identifier: bad) }
    end
  end

  test "ArgumentError for facility_identifier does not echo the caller's value" do
    blank_facility = "   "
    err = assert_raises(ArgumentError) { worklist(facility_identifier: blank_facility) }
    refute_includes err.message, blank_facility
    err = assert_raises(ArgumentError) { worklist(facility_identifier: :fac_410) }
    refute_includes err.message, "fac_410"
  end

  # -- tenant context ---------------------------------------------------------

  test "entries raises MissingTenantContextError without tenant context" do
    assert_raises(Corvid::MissingTenantContextError) { worklist.entries }
  end

  test "undetermined raises MissingTenantContextError without tenant context" do
    assert_raises(Corvid::MissingTenantContextError) { worklist.undetermined }
  end

  test "another tenant's renewals never appear on the worklist" do
    with_tenant(OTHER_TENANT) do
      record(patient: "pt_410_other", renewal_due_on: AS_OF)
    end

    with_tenant(TENANT) do
      record(patient: "pt_410_mine", renewal_due_on: AS_OF)
      list = worklist
      ids = list.entries.map(&:patient_identifier)
      assert_equal [ "pt_410_mine" ], ids
      refute_includes ids, "pt_410_other"
    end
  end

  # -- entries ----------------------------------------------------------------

  test "entries lists members whose current due date is on or before as_of plus window_days" do
    with_tenant(TENANT) do
      record(patient: "pt_410_b", renewal_due_on: AS_OF + 20.days)
      record(patient: "pt_410_a", renewal_due_on: AS_OF + 5.days)
      record(patient: "pt_410_far", renewal_due_on: AS_OF + WINDOW.days + 1.day)

      entries = worklist.entries
      assert_equal %w[pt_410_a pt_410_b], entries.map(&:patient_identifier)
      assert_equal Date.new(2026, 6, 20), entries.first.renewal_due_on
      assert_equal "eligibility_response", entries.first.source
      assert_equal AS_OF, entries.first.as_of_on
    end
  end

  test "entries includes overdue members and assigns status and days_until_due" do
    with_tenant(TENANT) do
      overdue_due = AS_OF - 3.days
      record(patient: "pt_410_late", renewal_due_on: overdue_due)
      due_soon_due = AS_OF + 10.days
      record(patient: "pt_410_soon", renewal_due_on: due_soon_due)

      list = worklist
      late = list.entries.find { |e| e.patient_identifier == "pt_410_late" }
      soon = list.entries.find { |e| e.patient_identifier == "pt_410_soon" }

      assert_equal :overdue, late.status
      assert_equal(-3, late.days_until_due)
      assert_equal :due_soon, soon.status
      assert_equal 10, soon.days_until_due
    end
  end

  test "due exactly on as_of is due_soon with zero days until due" do
    with_tenant(TENANT) do
      record(patient: "pt_410_on_as_of", renewal_due_on: AS_OF)

      entry = worklist.entries.find { |e| e.patient_identifier == "pt_410_on_as_of" }
      refute_nil entry
      assert_equal :due_soon, entry.status
      assert_equal 0, entry.days_until_due
    end
  end

  test "due exactly on as_of plus window_days is included and one day later is not" do
    with_tenant(TENANT) do
      on_boundary = AS_OF + WINDOW.days
      after_boundary = AS_OF + WINDOW.days + 1.day
      record(patient: "pt_410_edge", renewal_due_on: on_boundary)
      record(patient: "pt_410_out", renewal_due_on: after_boundary)

      ids = worklist.entries.map(&:patient_identifier)
      assert_includes ids, "pt_410_edge"
      refute_includes ids, "pt_410_out"
    end
  end

  test "a superseded older in-window row does not put a member on the worklist" do
    with_tenant(TENANT) do
      patient = "pt_410_hist"
      record(
        patient: patient,
        as_of_on: Date.new(2026, 5, 1),
        renewal_due_on: AS_OF + 5.days
      )
      record(
        patient: patient,
        as_of_on: Date.new(2026, 6, 1),
        renewal_due_on: AS_OF + WINDOW.days + 5.days
      )

      assert_empty worklist.entries
    end
  end

  test "entries are ordered oldest deadline first then patient_identifier" do
    with_tenant(TENANT) do
      record(patient: "pt_410_z", renewal_due_on: AS_OF + 10.days)
      record(patient: "pt_410_y", renewal_due_on: AS_OF + 10.days)
      record(patient: "pt_410_x", renewal_due_on: AS_OF - 1.day)

      ordered = worklist.entries.map(&:patient_identifier)
      assert_equal %w[pt_410_x pt_410_y pt_410_z], ordered
    end
  end

  # -- undetermined -----------------------------------------------------------

  test "undetermined lists current unknown renewal dates sorted by patient_identifier" do
    with_tenant(TENANT) do
      record(patient: "pt_410_u2", as_of_on: Date.new(2026, 6, 1), renewal_due_on: nil)
      record(patient: "pt_410_u1", as_of_on: Date.new(2026, 6, 2), renewal_due_on: nil)
      record(patient: "pt_410_dated", renewal_due_on: AS_OF + 5.days)

      assert_equal %w[pt_410_u1 pt_410_u2], worklist.undetermined
    end
  end

  test "undetermined members never appear in entries" do
    with_tenant(TENANT) do
      record(patient: "pt_410_unk_wl", renewal_due_on: nil)
      record(patient: "pt_410_due_wl", renewal_due_on: AS_OF)

      list = worklist
      assert_includes list.undetermined, "pt_410_unk_wl"
      refute_includes list.entries.map(&:patient_identifier), "pt_410_unk_wl"
    end
  end

  test "a newer nil due date supersedes an older dated row for undetermined" do
    with_tenant(TENANT) do
      patient = "pt_410_flip"
      record(patient: patient, as_of_on: Date.new(2026, 5, 1), renewal_due_on: AS_OF)
      record(patient: patient, as_of_on: Date.new(2026, 6, 1), renewal_due_on: nil)

      list = worklist
      assert_includes list.undetermined, patient
      refute_includes list.entries.map(&:patient_identifier), patient
    end
  end

  test "members with no renewal row appear in neither entries nor undetermined" do
    with_tenant(TENANT) do
      record(patient: "pt_410_only", renewal_due_on: AS_OF + 1.day)

      list = worklist
      assert_equal [ "pt_410_only" ], list.entries.map(&:patient_identifier)
      assert_empty list.undetermined
      refute_includes list.entries.map(&:patient_identifier), "pt_410_nobody"
      refute_includes list.undetermined, "pt_410_nobody"
    end
  end

  # -- facility filter --------------------------------------------------------

  test "facility_identifier narrows entries and undetermined to that facility" do
    with_tenant(TENANT) do
      record(patient: "pt_410_fa", facility: FACILITY, renewal_due_on: AS_OF)
      record(patient: "pt_410_fb", facility: FACILITY_B, renewal_due_on: AS_OF)
      record(patient: "pt_410_fu", facility: FACILITY, renewal_due_on: nil)

      scoped = worklist(facility_identifier: FACILITY)
      assert_equal [ "pt_410_fa" ], scoped.entries.map(&:patient_identifier)
      assert_equal [ "pt_410_fu" ], scoped.undetermined
    end
  end

  test "facility filter uses current row facility for in-window entries not an older row at another facility" do
    with_tenant(TENANT) do
      patient = "pt_410_fac_hist"
      in_window = AS_OF + 5.days
      record(
        patient: patient,
        as_of_on: Date.new(2026, 5, 1),
        facility: FACILITY,
        renewal_due_on: in_window
      )
      record(
        patient: patient,
        as_of_on: Date.new(2026, 6, 1),
        facility: FACILITY_B,
        renewal_due_on: in_window
      )

      at_b = worklist(facility_identifier: FACILITY_B).entries.map(&:patient_identifier)
      at_a = worklist(facility_identifier: FACILITY).entries.map(&:patient_identifier)
      assert_includes at_b, patient
      refute_includes at_a, patient
    end
  end

  test "facility filter uses current row facility for undetermined not an older dated row elsewhere" do
    with_tenant(TENANT) do
      patient = "pt_410_fac_nil"
      record(
        patient: patient,
        as_of_on: Date.new(2026, 5, 1),
        facility: FACILITY,
        renewal_due_on: AS_OF
      )
      record(
        patient: patient,
        as_of_on: Date.new(2026, 6, 1),
        facility: FACILITY_B,
        renewal_due_on: nil
      )

      scoped_b = worklist(facility_identifier: FACILITY_B)
      scoped_a = worklist(facility_identifier: FACILITY)
      assert_includes scoped_b.undetermined, patient
      refute_includes scoped_a.undetermined, patient
      refute_includes scoped_a.entries.map(&:patient_identifier), patient
    end
  end

  test "facility filter still lists unassigned current rows not only members at that facility" do
    with_tenant(TENANT) do
      in_window = AS_OF + 5.days
      record(patient: "pt_410_unasgn_dated", facility: nil, renewal_due_on: in_window)
      record(patient: "pt_410_unasgn_unk", facility: nil, renewal_due_on: nil)
      record(patient: "pt_410_at_b_only", facility: FACILITY_B, renewal_due_on: in_window)

      superseded = "pt_410_was_fac_now_nil"
      record(
        patient: superseded,
        as_of_on: Date.new(2026, 5, 1),
        facility: FACILITY,
        renewal_due_on: in_window
      )
      record(
        patient: superseded,
        as_of_on: Date.new(2026, 6, 1),
        facility: nil,
        renewal_due_on: in_window
      )

      scoped = worklist(facility_identifier: FACILITY)
      entry_ids = scoped.entries.map(&:patient_identifier)
      assert_includes entry_ids, "pt_410_unasgn_dated"
      assert_includes entry_ids, superseded
      assert_equal [ "pt_410_unasgn_unk" ], scoped.undetermined
      refute_includes entry_ids, "pt_410_at_b_only"
      refute_includes scoped.undetermined, "pt_410_at_b_only"
    end
  end

  # -- PHI filtered from inspect ----------------------------------------------

  test "entry and worklist inspect and to_s omit patient identifiers and renewal due dates" do
    with_tenant(TENANT) do
      due = Date.new(2026, 7, 4)
      record(patient: "pt_410_phi", renewal_due_on: due)
      record(patient: "pt_410_phi_u", renewal_due_on: nil)

      list = worklist
      list.entries
      list.undetermined

      entry = list.entries.find { |e| e.patient_identifier == "pt_410_phi" }
      refute_nil entry
      assert_equal "pt_410_phi", entry.patient_identifier
      assert_equal due, entry.renewal_due_on

      [ entry.inspect, entry.to_s ].each do |text|
        refute_includes text, "pt_410_phi"
        refute_includes text, "2026-07-04"
      end

      inspected = list.inspect
      refute_includes inspected, "pt_410_phi"
      refute_includes inspected, "2026-07-04"
      refute_includes inspected, "pt_410_phi_u"
    end
  end

  test "entry and worklist pretty_inspect and PP.pp omit patient identifiers and renewal due dates" do
    with_tenant(TENANT) do
      due = Date.new(2026, 7, 11)
      record(patient: "pt_410_pp", renewal_due_on: due)
      record(patient: "pt_410_pp_u", renewal_due_on: nil)

      list = worklist
      list.entries
      list.undetermined

      entry = list.entries.find { |e| e.patient_identifier == "pt_410_pp" }
      refute_nil entry

      pp_out = +""
      PP.pp(entry, pp_out)
      [ pp_out, entry.pretty_inspect, list.pretty_inspect ].each do |text|
        refute_includes text, "pt_410_pp"
        refute_includes text, "pt_410_pp_u"
        refute_includes text, due.iso8601
        refute_includes text, "2026-07-11"
      end
    end
  end

  # -- frozen value objects ---------------------------------------------------

  test "entries are frozen value objects and entries and undetermined return frozen arrays" do
    with_tenant(TENANT) do
      record(patient: "pt_410_frz", renewal_due_on: AS_OF)
      record(patient: "pt_410_frz_u", renewal_due_on: nil)

      list = worklist
      entries = list.entries
      undetermined = list.undetermined

      assert_predicate entries.first, :frozen?
      assert_predicate entries, :frozen?
      assert_predicate undetermined, :frozen?
    end
  end

  # -- corvid#410 amendment 4 (gate round 2) --------------------------------

  test "shared patient token on the worklist follows each tenant current renewal row" do
    patient = "pt_410_shared"
    in_window_due = AS_OF

    with_tenant(TENANT) do
      record(
        patient: patient,
        as_of_on: Date.new(2026, 5, 1),
        renewal_due_on: in_window_due
      )
    end

    with_tenant(OTHER_TENANT) do
      record(
        patient: patient,
        as_of_on: Date.new(2026, 6, 10),
        renewal_due_on: nil
      )
    end

    with_tenant(TENANT) do
      list = worklist
      entry_ids = list.entries.map(&:patient_identifier)
      assert_includes entry_ids, patient
      refute_includes list.undetermined, patient
    end

    with_tenant(OTHER_TENANT) do
      list = worklist
      assert_includes list.undetermined, patient
      refute_includes list.entries.map(&:patient_identifier), patient
    end
  end

  test "padded facility_identifier raises ArgumentError at construction" do
    [ " fac_410 ", "fac_410\n" ].each do |padded|
      assert_raises(ArgumentError) { worklist(facility_identifier: padded) }
    end
  end

  # -- corvid#410 amendment 5 (gate round 3) --------------------------------

  test "non-default-reform Date for as_of raises ArgumentError at construction" do
    [
      Date.new(2026, 6, 15, Date::JULIAN),
      Date.new(2026, 6, 15, Date::GREGORIAN)
    ].each do |bad_as_of|
      assert_raises(ArgumentError) { worklist(as_of: bad_as_of) }
    end
  end
end
