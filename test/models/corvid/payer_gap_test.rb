# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"

# corvid#1197: PayerGapList and PayerGap models
class Corvid::PayerGapTest < ActiveSupport::TestCase
  include DbConstraintHelpers
  include ActiveSupport::Testing::TimeHelpers

  TENANT = "tnt_1197"
  OTHER_TENANT = "tnt_1197_other"
  FACILITY = "fac_1197"
  PAYER = "PAYER-A"
  PATIENT = "pat-tok-1"
  MEASURE = "http://example.org/Measure/SYN001|1.0"
  PERIOD_START = Date.new(2027, 1, 1)
  PERIOD_END = Date.new(2027, 12, 31)
  RECEIVED_AT = Time.utc(2001, 3, 17, 12, 0, 0)

  def build_list(**attrs)
    Corvid::PayerGapList.new(
      {
        payer_identifier: PAYER,
        period_start_on: PERIOD_START,
        period_end_on: PERIOD_END,
        received_at: RECEIVED_AT,
        source_kind: "deqm",
        source_version: "v1",
        facility_identifier: FACILITY
      }.merge(attrs)
    )
  end

  def save_list!(**attrs)
    build_list(**attrs).tap(&:save!)
  end

  def build_gap(list:, **attrs)
    Corvid::PayerGap.new(
      {
        list: list,
        measure_identifier: MEASURE,
        member_token: "mbr_0001",
        status: "open",
        patient_identifier: PATIENT
      }.merge(attrs)
    )
  end

  def list_row(overrides = {})
    {
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      payer_identifier: PAYER,
      period_start_on: PERIOD_START,
      period_end_on: PERIOD_END,
      received_at: RECEIVED_AT,
      source_kind: "deqm",
      source_version: "v1"
    }.merge(overrides)
  end

  def gap_row(list_id, overrides = {})
    {
      payer_gap_list_id: list_id,
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      measure_identifier: MEASURE,
      member_token: "mbr_raw1",
      status: "open",
      patient_identifier: PATIENT
    }.merge(overrides)
  end

  # -- schema and associations ----------------------------------------------

  test "PayerGapList uses corvid_payer_gap_lists and has_many gaps" do
    assert_equal "corvid_payer_gap_lists", Corvid::PayerGapList.table_name
    list = Corvid::PayerGapList.reflect_on_association(:gaps)
    assert_equal :has_many, list.macro
  end

  test "PayerGap uses corvid_payer_gaps belongs_to list on payer_gap_list_id" do
    assert_equal "corvid_payer_gaps", Corvid::PayerGap.table_name
    assoc = Corvid::PayerGap.reflect_on_association(:list)
    assert_equal :belongs_to, assoc.macro
    assert_equal "payer_gap_list_id", assoc.foreign_key
  end

  test "both models inherit ApplicationRecord and include TenantScoped" do
    assert Corvid::PayerGapList < Corvid::ApplicationRecord
    assert Corvid::PayerGap < Corvid::ApplicationRecord
    assert_includes Corvid::PayerGapList.ancestors, Corvid::TenantScoped
    assert_includes Corvid::PayerGap.ancestors, Corvid::TenantScoped
  end

  test "queries without tenant context raise MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::PayerGapList.count }
    assert_raises(Corvid::MissingTenantContextError) { Corvid::PayerGap.count }
  end

  test "direct create without tenant raises before persisting" do
    assert_raises(Corvid::MissingTenantContextError) do
      build_list.save
    end
    assert_equal 0, Corvid::PayerGapList.unscoped.count
  end

  test "direct gap create without tenant raises before persisting" do
    with_tenant(TENANT) { @list_for_gap = save_list! }
    Corvid::TenantContext.reset!
    assert_raises(Corvid::MissingTenantContextError) do
      gap = Corvid::PayerGap.new(
        list: @list_for_gap,
        measure_identifier: MEASURE,
        member_token: "mbr_0001",
        status: "open",
        patient_identifier: PATIENT
      )
      gap.save
    end
    assert_equal 0, Corvid::PayerGap.unscoped.count
  end

  test "blank tenant on direct create raises before persisting" do
    with_tenant("") do
      assert_raises(Corvid::MissingTenantContextError) { build_list.save }
    end
    assert_equal 0, Corvid::PayerGapList.unscoped.count
  end

  # -- member_token ---------------------------------------------------------

  test "member_token accepts vault tokens" do
    with_tenant(TENANT) do
      list = save_list!
      gap = build_gap(list: list, member_token: "mbr_0001")
      assert gap.valid?, gap.errors.full_messages.join(", ")
    end
  end

  %w[12345678 MEMBER-1 a_tok mbr].each do |bad|
    test "member_token rejects #{bad.inspect}" do
      with_tenant(TENANT) do
        list = save_list!
        gap = build_gap(list: list, member_token: bad)
        refute gap.save
        assert gap.errors[:member_token].any?
      end
    end
  end

  test "the database rejects an invalid member_token" do
    with_tenant(TENANT) do
      list = save_list!
      assert_db_rejects do
        Corvid::PayerGap.insert_all([ gap_row(list.id, member_token: "raw-member-99") ])
      end
    end
  end

  # -- patient_identifier and status ----------------------------------------

  test "unmatched status requires nil patient_identifier" do
    with_tenant(TENANT) do
      list = save_list!
      gap = build_gap(list: list, status: "unmatched", patient_identifier: nil)
      assert gap.save, gap.errors.full_messages.inspect
    end
  end

  test "unmatched with a patient_identifier is invalid" do
    with_tenant(TENANT) do
      list = save_list!
      gap = build_gap(list: list, status: "unmatched", patient_identifier: PATIENT)
      refute gap.save
      assert gap.errors[:patient_identifier].any?
    end
  end

  %w[open closed].each do |status|
    test "#{status} requires patient_identifier" do
      with_tenant(TENANT) do
        list = save_list!
        gap = build_gap(list: list, status: status, patient_identifier: nil)
        refute gap.save
        assert gap.errors[:patient_identifier].any?
      end
    end
  end

  test "patient_identifier rejects invalid patterns" do
    with_tenant(TENANT) do
      list = save_list!
      gap = build_gap(list: list, patient_identifier: "has space")
      refute gap.save
      assert gap.errors[:patient_identifier].any?
    end
  end

  %w[open closed unmatched stale bogus].each do |status|
    test "stored status #{status.inspect} validation" do
      with_tenant(TENANT) do
        list = save_list!
        gap = build_gap(list: list, status: status)
        if %w[open closed unmatched].include?(status)
          gap.patient_identifier = nil if status == "unmatched"
          gap.patient_identifier = PATIENT if status != "unmatched"
          assert gap.valid?, gap.errors.full_messages.inspect
        else
          refute gap.save
          assert gap.errors[:status].any?
        end
      end
    end
  end

  test "the database rejects stale as a stored status" do
    with_tenant(TENANT) do
      list = save_list!
      assert_db_rejects { Corvid::PayerGap.insert_all([ gap_row(list.id, status: "stale") ]) }
    end
  end

  # -- measure_identifier payer_identifier source fields --------------------

  test "measure_identifier is required without whitespace up to 512 chars" do
    with_tenant(TENANT) do
      list = save_list!
      gap = build_gap(list: list, measure_identifier: "")
      refute gap.save
      gap = build_gap(list: list, measure_identifier: "has space")
      refute gap.save
      gap = build_gap(list: list, measure_identifier: "cms\u00a0122")
      refute gap.save
      assert gap.errors[:measure_identifier].any?
      long = "a" * 513
      gap = build_gap(list: list, measure_identifier: long)
      refute gap.save
      gap = build_gap(list: list, measure_identifier: MEASURE)
      assert gap.save
    end
  end

  test "measure_identifier of exactly 512 characters is accepted and stored" do
    with_tenant(TENANT) do
      list = save_list!
      measure = "m" + ("a" * 511)
      assert_equal 512, measure.length
      gap = build_gap(list: list, measure_identifier: measure)
      assert gap.save, gap.errors.full_messages.inspect
      assert_equal measure, gap.reload.measure_identifier
    end
  end

  test "the database rejects a measure_identifier longer than 512 characters" do
    with_tenant(TENANT) do
      list = save_list!
      long = "a" * 513
      assert_db_rejects do
        Corvid::PayerGap.insert_all([ gap_row(list.id, measure_identifier: long) ])
      end
    end
  end

  test "measure_identifier must be printable ASCII without spaces" do
    with_tenant(TENANT) do
      list = save_list!
      zwsp = "http://example.org/Measure/SYN\u200b001|1.0"
      gap = build_gap(list: list, measure_identifier: zwsp)
      refute gap.save
      assert gap.errors[:measure_identifier].any?

      non_ascii = "http://example.org/M\xe9asure/SYN001|1.0".dup.force_encoding(Encoding::UTF_8)
      gap = build_gap(list: list, measure_identifier: non_ascii)
      refute gap.save
      assert gap.errors[:measure_identifier].any?

      assert_db_rejects do
        Corvid::PayerGap.insert_all([ gap_row(list.id, measure_identifier: zwsp) ])
      end
      assert_db_rejects do
        Corvid::PayerGap.insert_all([ gap_row(list.id, measure_identifier: non_ascii) ])
      end
    end
  end

  test "the database rejects gap rows that violate patient and status pairing" do
    with_tenant(TENANT) do
      list = save_list!
      assert_db_rejects do
        Corvid::PayerGap.insert_all([
          gap_row(list.id, status: "unmatched", patient_identifier: PATIENT)
        ])
      end
      assert_db_rejects do
        Corvid::PayerGap.insert_all([
          gap_row(list.id, status: "open", patient_identifier: nil)
        ])
      end
      assert_db_rejects do
        Corvid::PayerGap.insert_all([
          gap_row(list.id, patient_identifier: "has space")
        ])
      end
    end
  end

  test "the database rejects a list payer_identifier containing a space" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::PayerGapList.insert_all([ list_row(payer_identifier: "bad payer") ])
      end
    end
  end

  test "payer_identifier follows patient token pattern on the list" do
    with_tenant(TENANT) do
      list = build_list(payer_identifier: "PAYER-A")
      assert list.save
      list = build_list(payer_identifier: "bad payer")
      refute list.save
    end
  end

  test "source_kind and source_version validations on the list" do
    with_tenant(TENANT) do
      list = build_list(source_kind: "deqm")
      assert list.save
      list = build_list(source_kind: "DEQM")
      refute list.save
      list = build_list(source_version: "")
      refute list.save
      list = build_list(source_version: "ver 1")
      refute list.save
    end
  end

  # -- period dates ---------------------------------------------------------

  JULIAN_PERIOD = Date.new(2027, 12, 20, Date::JULIAN)
  FRACTIONAL_PERIOD = Date.new(2027, 12, 31) + Rational(1, 2)

  test "calendar_date is nil for a Julian Date and a Date with a fractional day" do
    assert_nil Corvid::PayerGapList.calendar_date(JULIAN_PERIOD)
    assert_predicate FRACTIONAL_PERIOD.day_fraction, :nonzero?
    assert_nil Corvid::PayerGapList.calendar_date(FRACTIONAL_PERIOD)
  end

  [ [ "Julian calendar", JULIAN_PERIOD ], [ "fractional day", FRACTIONAL_PERIOD ] ].each do |label, bad_date|
    %i[period_start_on period_end_on].each do |attr|
      test "#{attr} refuses a #{label} with a validation error and writes nothing" do
        with_tenant(TENANT) do
          list = if attr == :period_start_on
            build_list(period_start_on: bad_date, period_end_on: PERIOD_END)
          else
            build_list(period_start_on: PERIOD_START, period_end_on: bad_date)
          end
          refute list.save
          assert list.errors[attr].any?
          assert_equal 0, Corvid::PayerGapList.unscoped.count
        end
      end

      test "create! raises RecordInvalid when #{attr} has a #{label} and writes nothing" do
        with_tenant(TENANT) do
          attrs = {
            payer_identifier: PAYER,
            period_start_on: PERIOD_START,
            period_end_on: PERIOD_END,
            received_at: RECEIVED_AT,
            source_kind: "deqm",
            source_version: "v1",
            facility_identifier: FACILITY,
            attr => bad_date
          }
          assert_raises(ActiveRecord::RecordInvalid) do
            Corvid::PayerGapList.create!(attrs)
          end
          assert_equal 0, Corvid::PayerGapList.unscoped.count
        end
      end
    end
  end

  test "period dates accept Date or ISO-8601 YYYY-MM-DD strings only" do
    with_tenant(TENANT) do
      list = build_list(period_start_on: "2027-01-01", period_end_on: "2027-12-31")
      assert list.save, list.errors.full_messages.inspect
      list = build_list(period_start_on: "03/01/2027")
      refute list.save
      list = build_list(period_start_on: 20_270_101)
      refute list.save
      list = build_list(period_start_on: DateTime.new(2027, 1, 1))
      refute list.save
    end
  end

  test "period_end_on must be on or after period_start_on" do
    with_tenant(TENANT) do
      list = build_list(period_start_on: PERIOD_END, period_end_on: PERIOD_START)
      refute list.save
      assert list.errors[:period_end_on].any?
    end
  end

  test "the database rejects period_end before period_start on lists" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::PayerGapList.insert_all([
          list_row(period_start_on: PERIOD_END, period_end_on: PERIOD_START)
        ])
      end
    end
  end

  test "the database accepts valid raw rows so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      Corvid::PayerGapList.insert_all([ list_row ])
      list_id = Corvid::PayerGapList.unscoped.pick(:id)
      Corvid::PayerGap.insert_all([ gap_row(list_id) ])
      assert_equal 1, Corvid::PayerGapList.unscoped.count
      assert_equal 1, Corvid::PayerGap.unscoped.count
    end
  end

  test "received_at is required and not defaulted" do
    with_tenant(TENANT) do
      list = build_list(received_at: nil)
      refute list.save
      assert list.errors[:received_at].any?
    end
  end

  test "nothing on list or gap is silently defaulted" do
    with_tenant(TENANT) do
      list = Corvid::PayerGapList.new
      refute list.valid?
      %i[payer_identifier period_start_on period_end_on received_at source_kind source_version].each do |attr|
        assert list.errors[attr].any?, "expected error on #{attr}"
      end
    end
  end

  # -- gap tenant and facility must match list --------------------------------

  test "gap tenant_identifier and facility_identifier must match its list" do
    list_id = nil
    with_tenant(TENANT) do
      list_id = save_list!.id
      assert_db_rejects do
        Corvid::PayerGap.insert_all([
          gap_row(list_id, facility_identifier: "fac_other")
        ])
      end
    end
    with_tenant(OTHER_TENANT) do
      assert_db_rejects do
        Corvid::PayerGap.insert_all([
          gap_row(list_id, tenant_identifier: OTHER_TENANT)
        ])
      end
    end
  end

  test "explicit tenant_identifier on a list differing from tenant context is invalid and writes nothing" do
    with_tenant(TENANT) do
      list = build_list(tenant_identifier: OTHER_TENANT)
      refute list.save
      assert list.errors[:tenant_identifier].any?
      assert_equal 0, Corvid::PayerGapList.unscoped.count
    end
  end

  test "explicit tenant_identifier on a gap differing from tenant context is invalid and writes nothing" do
    with_tenant(TENANT) do
      list = save_list!
      gap = build_gap(list: list, tenant_identifier: OTHER_TENANT)
      refute gap.save
      assert gap.errors[:tenant_identifier].any?
      assert_equal 1, Corvid::PayerGapList.unscoped.count
      assert_equal 0, Corvid::PayerGap.unscoped.count
    end
  end

  # -- model-level immutability ---------------------------------------------

  test "model update and destroy return false for lists and gaps" do
    with_tenant(TENANT) do
      list = save_list!
      gap = build_gap(list: list).tap(&:save!)
      assert_equal false, list.update(payer_identifier: "PAYER-B")
      assert_equal false, list.destroy
      assert_equal false, gap.update(status: "closed")
      assert_equal false, gap.destroy
      assert Corvid::PayerGapList.exists?(list.id)
      assert Corvid::PayerGap.exists?(gap.id)
    end
  end

  test "database refuses UPDATE and DELETE on lists and gaps" do
    with_tenant(TENANT) do
      list = save_list!
      gap = build_gap(list: list).tap(&:save!)
      assert_db_rejects { list.update_column(:payer_identifier, "PAYER-B") }
      assert_db_rejects { Corvid::PayerGapList.where(id: list.id).update_all(payer_identifier: "PAYER-B") }
      assert_db_rejects { list.delete }
      assert_db_rejects { Corvid::PayerGapList.where(id: list.id).delete_all }
      assert_db_rejects { gap.update_column(:status, "closed") }
      assert_db_rejects { Corvid::PayerGap.where(id: gap.id).delete_all }
      assert_db_rejects do
        conn = Corvid::ApplicationRecord.connection
        conn.execute(
          "UPDATE corvid_payer_gaps SET status = 'closed' WHERE id = #{conn.quote(gap.id)}"
        )
      end
    end
  end

  test "record! inside a caller outer transaction still persists" do
    with_tenant(TENANT) do
      Corvid::TenantContext.current_facility_identifier = FACILITY
      ActiveRecord::Base.transaction do
        Corvid::PayerGaps.record!(
          payer_identifier: PAYER,
          period_start_on: PERIOD_START,
          period_end_on: PERIOD_END,
          received_at: RECEIVED_AT,
          source_kind: "deqm",
          source_version: "v1",
          gaps: [
            {
              measure_identifier: MEASURE,
              member_token: "mbr_outer",
              status: "open",
              patient_identifier: PATIENT
            }
          ]
        )
      end
      assert_equal 1, Corvid::PayerGapList.count
    end
  end
end

# Committed-transaction tests: gaps are sealed when the writing transaction commits.
class Corvid::PayerGapSealedTest < ActiveSupport::TestCase
  include DbConstraintHelpers

  self.use_transactional_tests = false

  TENANT = "tnt_1197_seal"
  FACILITY = "fac_1197_seal"
  PAYER = "PAYER-A"
  PATIENT = "pat-tok-1"
  MEASURE = "http://example.org/Measure/SYN001|1.0"
  RECEIVED_AT = Time.utc(2001, 3, 17, 12, 0, 0)

  test "a gap cannot be inserted into a list after the writing transaction committed" do
    list_id = nil
    with_tenant(TENANT) do
      Corvid::TenantContext.current_facility_identifier = FACILITY
      list = Corvid::PayerGaps.record!(
        payer_identifier: PAYER,
        period_start_on: Date.new(2027, 1, 1),
        period_end_on: Date.new(2027, 12, 31),
        received_at: RECEIVED_AT,
        source_kind: "deqm",
        source_version: "v1",
        gaps: [
          {
            measure_identifier: MEASURE,
            member_token: "mbr_seal1",
            status: "open",
            patient_identifier: PATIENT
          }
        ]
      )
      list_id = list.id
    end

    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::PayerGap.insert_all([
          {
            payer_gap_list_id: list_id,
            tenant_identifier: TENANT,
            facility_identifier: FACILITY,
            measure_identifier: MEASURE,
            member_token: "mbr_seal2",
            status: "open",
            patient_identifier: PATIENT
          }
        ])
      end
    end
  ensure
    if Corvid.const_defined?(:PayerGapList, false) &&
         (Corvid::PayerGapList.unscoped.exists? || Corvid::PayerGap.unscoped.exists?)
      Corvid::ApplicationRecord.connection.truncate_tables(
        "corvid_payer_gaps", "corvid_payer_gap_lists"
      )
    end
  end
end
