# frozen_string_literal: true

require "test_helper"
require "pp"
require_relative "../../support/db_constraint_helpers"

# corvid#1197: PayerGaps.record! and PayerGaps.current_for
class Corvid::PayerGapsTest < ActiveSupport::TestCase
  include DbConstraintHelpers
  include ActiveSupport::Testing::TimeHelpers

  TENANT = "tnt_1197"
  OTHER_TENANT = "tnt_1197_other"
  FAC_A = "fac_1197_a"
  FAC_B = "fac_1197_b"
  PAYER_A = "PAYER-A"
  PAYER_B = "PAYER-B"
  PATIENT_1 = "pat-tok-1"
  PATIENT_2 = "pat-tok-2"
  MEASURE = "http://example.org/Measure/SYN001|1.0"
  MEASURE_B = "http://example.org/Measure/SYN002|2.0"
  PERIOD_JAN_2027_END = Date.new(2027, 1, 31)
  PERIOD_2027_SHORT_END = Date.new(2027, 12, 30)
  RECEIVED_EARLIER = Time.utc(2001, 3, 17, 10, 0, 0)
  RECEIVED_LATER = Time.utc(2001, 3, 17, 14, 0, 0)
  PERIOD_2026_START = Date.new(2026, 1, 1)
  PERIOD_2026_END = Date.new(2026, 12, 31)
  PERIOD_2027_START = Date.new(2027, 1, 1)
  PERIOD_2027_END = Date.new(2027, 12, 31)
  QUERY_2027 = Date.new(2027, 3, 1)

  def with_facility(facility)
    previous = Corvid::TenantContext.current_facility_identifier
    Corvid::TenantContext.current_facility_identifier = facility
    yield
  ensure
    Corvid::TenantContext.current_facility_identifier = previous
  end

  def open_gap(patient: PATIENT_1, member: "mbr_0001", measure: MEASURE)
    {
      measure_identifier: measure,
      member_token: member,
      status: "open",
      patient_identifier: patient
    }
  end

  def record_list!(received_at: RECEIVED_EARLIER, gaps: :__default__, **attrs)
    gaps = [ open_gap ] if gaps == :__default__
    defaults = {
      payer_identifier: PAYER_A,
      period_start_on: PERIOD_2027_START,
      period_end_on: PERIOD_2027_END,
      received_at: received_at,
      source_kind: "deqm",
      source_version: "v1",
      gaps: gaps
    }
    Corvid::PayerGaps.record!(**defaults.merge(attrs))
  end

  # -- record! --------------------------------------------------------------

  test "record! writes one list and gaps atomically and returns the list" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        list = record_list!
        assert_kind_of Corvid::PayerGapList, list
        assert list.persisted?
        assert_equal 1, list.gaps.count
        assert_equal TENANT, list.tenant_identifier
        assert_equal FAC_A, list.facility_identifier
      end
    end
  end

  test "record! accepts an empty gaps array" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        list = record_list!(gaps: [])
        assert list.persisted?
        assert_equal 0, list.gaps.count
      end
    end
  end

  test "record! rolls back the whole list when one gap is invalid" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        gaps = [
          open_gap,
          open_gap(member: "not-a-vault-token", patient: PATIENT_2)
        ]
        assert_raises(ActiveRecord::RecordInvalid) { record_list!(gaps: gaps) }
        assert_equal 0, Corvid::PayerGapList.unscoped.count
        assert_equal 0, Corvid::PayerGap.unscoped.count
      end
    end
  end

  [ nil, "not-an-array", 1 ].each do |bad_gaps|
    test "record! rejects gaps #{bad_gaps.inspect} with ArgumentError" do
      with_tenant(TENANT) do
        with_facility(FAC_A) do
          assert_raises(ArgumentError) do
            record_list!(gaps: bad_gaps)
          end
          assert_equal 0, Corvid::PayerGapList.unscoped.count
        end
      end
    end
  end

  test "record! without tenant raises MissingTenantContextError and writes nothing" do
    assert_raises(Corvid::MissingTenantContextError) { record_list! }
    assert_equal 0, Corvid::PayerGapList.unscoped.count
    assert_equal 0, Corvid::PayerGap.unscoped.count
  end

  test "record! with blank tenant raises MissingTenantContextError and writes nothing" do
    with_tenant("") do
      assert_raises(Corvid::MissingTenantContextError) { record_list! }
    end
    assert_equal 0, Corvid::PayerGapList.unscoped.count
  end

  test "record! uses current facility context on the list" do
    with_tenant(TENANT) do
      with_facility(nil) do
        list = record_list!
        assert_nil list.facility_identifier
      end
      with_facility(FAC_A) do
        list = record_list!(received_at: RECEIVED_LATER)
        assert_equal FAC_A, list.facility_identifier
      end
    end
  end

  test "record! accepts facility_identifier keyword overriding facility context" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        list = record_list!(facility_identifier: FAC_B, received_at: RECEIVED_LATER)
        assert_equal FAC_B, list.facility_identifier
        gap = list.gaps.sole
        assert_equal FAC_B, gap.facility_identifier
      end
      with_facility(FAC_A) do
        list = record_list!(facility_identifier: nil, received_at: RECEIVED_EARLIER)
        assert_nil list.facility_identifier
        assert_nil list.gaps.sole.facility_identifier
      end
    end
  end

  [ false, true, 5 ].each do |bad_facility|
    test "record! rejects facility_identifier #{bad_facility.inspect} with RecordInvalid and writes nothing" do
      with_tenant(TENANT) do
        with_facility(FAC_A) do
          assert_raises(ActiveRecord::RecordInvalid) do
            record_list!(facility_identifier: bad_facility)
          end
          assert_equal 0, Corvid::PayerGapList.unscoped.count
          assert_equal 0, Corvid::PayerGap.unscoped.count
        end
      end
    end
  end

  # -- current_for period and stale -----------------------------------------

  test "current_for returns an open gap when the list period covers on" do
    with_tenant(TENANT) do
      with_facility(FAC_A) { record_list! }
      gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
      assert_equal 1, gaps.size
      assert_equal "open", gaps.first.status
    end
  end

  test "current_for includes period boundaries inclusively" do
    with_tenant(TENANT) do
      with_facility(FAC_A) { record_list! }
      [ PERIOD_2027_START, PERIOD_2027_END ].each do |on|
        gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: on)
        assert_equal 1, gaps.size, "expected gap on #{on}"
        assert_equal "open", gaps.first.status
      end
    end
  end

  test "current_for does not return gaps when on is before period_start_on" do
    with_tenant(TENANT) do
      with_facility(FAC_A) { record_list! }
      gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: Date.new(2026, 12, 31))
      assert_empty gaps
    end
  end

  test "current_for reads gaps from an expired list as stale not open" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(
          period_start_on: PERIOD_2026_START,
          period_end_on: PERIOD_2026_END
        )
      end
      gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
      assert_equal 1, gaps.size
      assert_equal "stale", gaps.first.status
      refute_equal "open", gaps.first.status
    end
  end

  test "stored closed status on an expired list still reads stale" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(
          period_start_on: PERIOD_2026_START,
          period_end_on: PERIOD_2026_END,
          gaps: [ open_gap.merge(status: "closed") ]
        )
      end
      gap = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).sole
      assert_equal "stale", gap.status
    end
  end

  # -- supersession ---------------------------------------------------------

  test "current_for reads only the list with the latest received_at in a series" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(gaps: [ open_gap(member: "mbr_old") ], received_at: RECEIVED_EARLIER)
        record_list!(
          gaps: [ open_gap(member: "mbr_new", measure: MEASURE_B) ],
          received_at: RECEIVED_LATER
        )
      end
      gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
      assert_equal 1, gaps.size
      assert_equal MEASURE_B, gaps.first.measure_identifier
    end
  end

  test "tie on received_at picks the list with the highest id" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(gaps: [ open_gap(member: "mbr_a") ], received_at: RECEIVED_EARLIER)
        record_list!(
          gaps: [ open_gap(member: "mbr_b", measure: MEASURE_B) ],
          received_at: RECEIVED_EARLIER
        )
      end
      gap = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).sole
      assert_equal MEASURE_B, gap.measure_identifier
    end
  end

  test "a newer list that omits a gap removes it from current_for" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(
          gaps: [
            open_gap,
            open_gap(patient: PATIENT_2, member: "mbr_0002", measure: MEASURE_B)
          ]
        )
        record_list!(gaps: [ open_gap ], received_at: RECEIVED_LATER)
      end
      gaps = Corvid::PayerGaps.current_for(PATIENT_2, on: QUERY_2027)
      assert_empty gaps
    end
  end

  test "an empty newer list removes all gaps from current_for" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!
        record_list!(gaps: [], received_at: RECEIVED_LATER)
      end
      assert_empty Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
    end
  end

  test "lists for another payer do not supersede" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(payer_identifier: PAYER_A)
        record_list!(
          payer_identifier: PAYER_B,
          gaps: [],
          received_at: RECEIVED_LATER
        )
      end
      assert_equal 1, Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).size
    end
  end

  test "lists for another period do not supersede" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!
        record_list!(
          period_start_on: PERIOD_2026_START,
          period_end_on: PERIOD_2026_END,
          gaps: [],
          received_at: RECEIVED_LATER
        )
      end
      assert_equal 1, Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).size
    end
  end

  test "lists for another facility do not supersede" do
    with_tenant(TENANT) do
      with_facility(FAC_A) { record_list! }
      with_facility(FAC_B) do
        record_list!(gaps: [], received_at: RECEIVED_LATER)
      end
      assert_equal 1, Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).size
    end
  end

  test "nil facility_identifier forms its own supersession series" do
    with_tenant(TENANT) do
      with_facility(FAC_A) { record_list! }
      with_facility(nil) do
        record_list!(gaps: [], received_at: RECEIVED_LATER)
      end
      assert_equal 1, Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).size
    end
  end

  test "an older received_at recorded after a newer list does not supersede" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(
          gaps: [ open_gap(measure: MEASURE_B) ],
          received_at: RECEIVED_LATER
        )
        record_list!(gaps: [], received_at: RECEIVED_EARLIER)
      end
      gap = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).sole
      assert_equal MEASURE_B, gap.measure_identifier
    end
  end

  test "supersession applies to expired periods" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(
          period_start_on: PERIOD_2026_START,
          period_end_on: PERIOD_2026_END,
          gaps: [ open_gap(measure: MEASURE_B) ],
          received_at: RECEIVED_EARLIER
        )
        record_list!(
          period_start_on: PERIOD_2026_START,
          period_end_on: PERIOD_2026_END,
          gaps: [],
          received_at: RECEIVED_LATER
        )
      end
      assert_empty Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
    end
  end

  # -- replacement (same payer, facility, period) ---------------------------

  test "a later list replaces an earlier one only with the same payer facility and period" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(gaps: [ open_gap(member: "mbr_old") ], received_at: RECEIVED_EARLIER)
        record_list!(
          gaps: [ open_gap(member: "mbr_new", measure: MEASURE_B) ],
          received_at: RECEIVED_LATER
        )
      end
      gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
      assert_equal 1, gaps.size
      assert_equal MEASURE_B, gaps.first.measure_identifier
      assert_equal "mbr_new", gaps.first.member_token
    end
  end

  test "replacement matches nil facility on both lists" do
    with_tenant(TENANT) do
      with_facility(nil) do
        record_list!(received_at: RECEIVED_EARLIER)
        record_list!(gaps: [], received_at: RECEIVED_LATER)
      end
      assert_empty Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
    end
  end

  # -- overlapping-period stale (not replacement) ---------------------------

  test "Jan-only then full-year later lists return stale then closed on 2027-01-15" do
    on = Date.new(2027, 1, 15)
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(
          period_start_on: PERIOD_2027_START,
          period_end_on: PERIOD_JAN_2027_END,
          received_at: RECEIVED_EARLIER
        )
        record_list!(
          gaps: [ open_gap.merge(status: "closed") ],
          received_at: RECEIVED_LATER
        )
      end
      gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: on)
      assert_equal 2, gaps.size
      older = gaps.find { |g| g.period_end_on == PERIOD_JAN_2027_END }
      newer = gaps.find { |g| g.period_end_on == PERIOD_2027_END }
      assert_equal "stale", older.status
      refute_includes %w[open closed unmatched], older.status
      assert_equal "closed", newer.status
    end
  end

  test "a later overlapping list without the patient leaves the older gap stale" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(received_at: RECEIVED_EARLIER)
        record_list!(
          period_start_on: PERIOD_2027_START,
          period_end_on: PERIOD_2027_SHORT_END,
          gaps: [],
          received_at: RECEIVED_LATER
        )
      end
      [ QUERY_2027, PERIOD_2027_END ].each do |on|
        gap = Corvid::PayerGaps.current_for(PATIENT_1, on: on).sole
        assert_equal "stale", gap.status, "expected stale on #{on}"
        refute_includes %w[open closed unmatched], gap.status
      end
    end
  end

  test "later nil-facility list for the same payer and period leaves a facility gap stale not replaced" do
    with_tenant(TENANT) do
      older = nil
      newer = nil
      with_facility(FAC_A) { older = record_list!(received_at: RECEIVED_EARLIER) }
      with_facility(nil) do
        newer = record_list!(
          gaps: [ open_gap(member: "mbr_nil-fac") ],
          received_at: RECEIVED_LATER
        )
      end
      gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
      assert_equal 2, gaps.size
      assert_equal "stale", gaps.find { |g| g.list_id == older.id }.status
      assert_equal "open", gaps.find { |g| g.list_id == newer.id }.status
    end
  end

  test "later facility list for the same payer and period leaves an earlier nil-facility gap stale" do
    with_tenant(TENANT) do
      older = nil
      newer = nil
      with_facility(nil) { older = record_list!(received_at: RECEIVED_EARLIER) }
      with_facility(FAC_A) do
        newer = record_list!(
          gaps: [ open_gap(member: "mbr_fac-after-nil") ],
          received_at: RECEIVED_LATER
        )
      end
      gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
      assert_equal 2, gaps.size
      assert_equal "stale", gaps.find { |g| g.list_id == older.id }.status
      assert_equal "open", gaps.find { |g| g.list_id == newer.id }.status
    end
  end

  test "overlapping lists at two different non-nil facilities do not stale each other" do
    with_tenant(TENANT) do
      older = nil
      with_facility(FAC_A) { older = record_list!(received_at: RECEIVED_EARLIER) }
      with_facility(FAC_B) do
        record_list!(
          gaps: [ open_gap(member: "mbr_fac-b") ],
          received_at: RECEIVED_LATER
        )
      end
      gap = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).find { |g| g.list_id == older.id }
      assert_equal "open", gap.status
    end
  end

  test "a later overlapping list whose period has not started by on leaves the older gap open" do
    later_start = Date.new(2027, 6, 1)
    on = Date.new(2027, 3, 1)
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        older = record_list!(received_at: RECEIVED_EARLIER)
        record_list!(
          period_start_on: later_start,
          period_end_on: PERIOD_2027_END,
          gaps: [ open_gap(member: "mbr_summer", measure: MEASURE_B) ],
          received_at: RECEIVED_LATER
        )
        gap = Corvid::PayerGaps.current_for(PATIENT_1, on: on).find { |g| g.list_id == older.id }
        assert_equal "open", gap.status
      end
    end
  end

  test "a later overlapping list from another payer leaves the older gap open" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        older = record_list!(payer_identifier: PAYER_A, received_at: RECEIVED_EARLIER)
        record_list!(
          payer_identifier: PAYER_B,
          gaps: [ open_gap(member: "mbr_other-payer", measure: MEASURE_B) ],
          received_at: RECEIVED_LATER
        )
        gap = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).find { |g| g.list_id == older.id }
        assert_equal "open", gap.status
      end
    end
  end

  test "stale from overlap uses later received_at with id tie-break" do
    on = Date.new(2027, 1, 15)
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        jan_list = record_list!(
          period_start_on: PERIOD_2027_START,
          period_end_on: PERIOD_JAN_2027_END,
          gaps: [ open_gap(member: "mbr_jan") ],
          received_at: RECEIVED_EARLIER
        )
        full_list = record_list!(
          gaps: [ open_gap(member: "mbr_full") ],
          received_at: RECEIVED_EARLIER
        )
        refute_operator full_list.id, :<, jan_list.id
        gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: on)
        assert_equal "stale", gaps.find { |g| g.list_id == jan_list.id }.status
        assert_equal "open", gaps.find { |g| g.list_id == full_list.id }.status
      end
    end
  end

  # -- tenant scope on read -------------------------------------------------

  test "current_for is tenant-wide across facilities" do
    with_tenant(TENANT) do
      with_facility(FAC_A) { record_list! }
      with_facility(FAC_B) do
        gaps = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
        assert_equal 1, gaps.size
      end
    end
  end

  test "current_for never returns another tenant's gaps" do
    with_tenant(TENANT) do
      with_facility(FAC_A) { record_list! }
    end
    with_tenant(OTHER_TENANT) do
      with_facility(FAC_A) do
        assert_empty Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
      end
    end
  end

  # -- current_for inside unscoped -------------------------------------------

  UNSCOPED_READ_WRAPPERS = [
    [ "PayerGapList.unscoped", ->(&block) { Corvid::PayerGapList.unscoped(&block) } ],
    [ "PayerGap.unscoped", ->(&block) { Corvid::PayerGap.unscoped(&block) } ]
  ].tap do |wrappers|
    wrappers << [
      "PayerGapList and PayerGap unscoped nested",
      ->(&block) { Corvid::PayerGapList.unscoped { Corvid::PayerGap.unscoped(&block) } }
    ]
  end.freeze

  UNSCOPED_READ_WRAPPERS.each do |label, inside_unscoped|
    test "inside #{label} another tenant's later list does not remove this tenant's gap" do
      with_tenant(TENANT) do
        with_facility(FAC_A) { record_list! }
      end
      with_tenant(OTHER_TENANT) do
        with_facility(FAC_A) { record_list!(gaps: [], received_at: RECEIVED_LATER) }
      end
      with_tenant(TENANT) do
        gaps = inside_unscoped.call { Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027) }
        assert_equal 1, gaps.size
        assert_equal "open", gaps.first.status
      end
    end

    test "inside #{label} a tenant with no lists gets [] when another tenant has a gap" do
      with_tenant(OTHER_TENANT) do
        with_facility(FAC_A) { record_list! }
      end
      with_tenant(TENANT) do
        gaps = inside_unscoped.call { Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027) }
        assert_empty gaps
      end
    end
  end

  test "current_for without tenant raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
    end
  end

  test "current_for with blank tenant raises MissingTenantContextError" do
    with_tenant("") do
      assert_raises(Corvid::MissingTenantContextError) do
        Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027)
      end
    end
  end

  # -- current_for arguments ------------------------------------------------

  [ nil, "", 42, :pat ].each do |bad_token|
    test "current_for rejects patient token #{bad_token.inspect} with ArgumentError" do
      with_tenant(TENANT) do
        error = assert_raises(ArgumentError) do
          Corvid::PayerGaps.current_for(bad_token, on: QUERY_2027)
        end
        refute_includes error.message, bad_token.to_s if bad_token.present?
      end
    end
  end

  test "current_for with nil patient never returns unmatched gaps" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        record_list!(
          gaps: [
            {
              measure_identifier: MEASURE,
              member_token: "mbr_unmatched",
              status: "unmatched",
              patient_identifier: nil
            }
          ]
        )
      end
      assert_raises(ArgumentError) { Corvid::PayerGaps.current_for(nil, on: QUERY_2027) }
    end
  end

  [ nil, "2027-03-01", Time.utc(2027, 3, 1), DateTime.new(2027, 3, 1) ].each do |bad_on|
    test "current_for rejects on value #{bad_on.class} with ArgumentError" do
      with_tenant(TENANT) do
        error = assert_raises(ArgumentError) do
          Corvid::PayerGaps.current_for(PATIENT_1, on: bad_on)
        end
        refute_includes error.message, bad_on.to_s if bad_on
      end
    end
  end

  JULIAN_ON = Date.new(2027, 12, 20, Date::JULIAN)
  FRACTIONAL_ON = Date.new(2027, 12, 31) + Rational(1, 2)

  [ [ "Julian calendar", JULIAN_ON ], [ "fractional day", FRACTIONAL_ON ] ].each do |label, bad_on|
    test "current_for rejects on with a #{label} with ArgumentError" do
      with_tenant(TENANT) do
        with_facility(FAC_A) { record_list! }
        assert_raises(ArgumentError) { Corvid::PayerGaps.current_for(PATIENT_1, on: bad_on) }
      end
    end
  end

  # -- value object shape ---------------------------------------------------

  test "current_for returns read-only value objects not ActiveRecord rows" do
    with_tenant(TENANT) do
      with_facility(FAC_A) { record_list! }
      gap = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).sole
      refute_kind_of ActiveRecord::Base, gap
      %w[
        status measure_identifier payer_identifier period_start_on period_end_on
        received_at member_token patient_identifier list_id
      ].each do |attr|
        assert gap.respond_to?(attr), "expected ##{attr}"
      end
      assert_equal "open", gap.status
      assert_equal PAYER_A, gap.payer_identifier
      assert_equal PATIENT_1, gap.patient_identifier
      assert gap.list_id.present?
    end
  end

  test "value object inspect omits member_token and patient_identifier" do
    with_tenant(TENANT) do
      with_facility(FAC_A) { record_list! }
      gap = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).sole
      text = gap.inspect
      refute_includes text, "mbr_0001"
      refute_includes text, PATIENT_1
    end
  end

  test "value object to_s interpolation and pretty_inspect omit member_token and patient_identifier" do
    with_tenant(TENANT) do
      with_facility(FAC_A) { record_list! }
      gap = Corvid::PayerGaps.current_for(PATIENT_1, on: QUERY_2027).sole

      pp_out = +""
      PP.pp(gap, pp_out)
      [ gap.to_s, "#{gap}", gap.pretty_inspect, pp_out ].each do |text|
        refute_includes text, "mbr_0001"
        refute_includes text, PATIENT_1
      end
    end
  end

  # -- received_at future limit ---------------------------------------------

  JULIAN_PERIOD = Date.new(2027, 12, 20, Date::JULIAN)
  FRACTIONAL_PERIOD = Date.new(2027, 12, 31) + Rational(1, 2)

  [ [ "Julian calendar", JULIAN_PERIOD ], [ "fractional day", FRACTIONAL_PERIOD ] ].each do |label, bad_date|
    %i[period_start_on period_end_on].each do |attr|
      test "record! rejects #{attr} with a #{label} with RecordInvalid and writes nothing" do
        with_tenant(TENANT) do
          with_facility(FAC_A) do
            attrs = { attr => bad_date }
            assert_raises(ActiveRecord::RecordInvalid) { record_list!(**attrs) }
            assert_equal 0, Corvid::PayerGapList.unscoped.count
            assert_equal 0, Corvid::PayerGap.unscoped.count
          end
        end
      end
    end
  end

  test "record! rejects received_at more than five minutes in the future" do
    with_tenant(TENANT) do
      with_facility(FAC_A) do
        travel_to Time.utc(2001, 3, 17, 12, 0, 0) do
          assert_raises(ActiveRecord::RecordInvalid) do
            record_list!(received_at: 6.minutes.from_now)
          end
          assert_equal 0, Corvid::PayerGapList.unscoped.count
        end
      end
    end
  end
end
