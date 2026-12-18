# frozen_string_literal: true

require "test_helper"

# corvid#420: staff-recorded Medicaid Indian exemption status from documentary
# evidence; a missing record reads unknown, never not_exempt.
class Corvid::MedicaidExemptionRecordTest < ActiveSupport::TestCase
  include ActiveSupport::Testing::TimeHelpers

  TENANT = "tnt_420"
  OTHER_TENANT = "tnt_420_other"
  FACILITY = "fac_420"
  STAFF = "staff_420_1"
  PERSON_A = "per_420_a"
  PERSON_B = "per_420_b"
  PERSON_PAD = "per_420_pad"
  EVIDENCE = "evtok_420_a"
  T0 = Time.utc(2026, 6, 1, 12, 0, 0)

  def build_record(**attrs)
    Corvid::MedicaidExemptionRecord.new(
      {
        person_identifier: PERSON_A,
        status: "exempt",
        basis: "tribal_enrollment_document",
        evidence_token: EVIDENCE,
        recorded_by_identifier: STAFF,
        recorded_at: T0,
        facility_identifier: FACILITY
      }.merge(attrs)
    )
  end

  def record(**attrs)
    build_record(**attrs).tap(&:save!)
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
      person_identifier: PERSON_A,
      status: "exempt",
      basis: "tribal_enrollment_document",
      evidence_token: EVIDENCE,
      recorded_by_identifier: STAFF,
      recorded_at: T0
    }.merge(overrides)
  end

  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError, Corvid::MissingTenantContextError
    true
  end

  # -- constants and schema -------------------------------------------------

  test "status and basis codes match the issue code lists" do
    assert_equal %w[exempt not_exempt unknown], Corvid::MedicaidExemptionRecord::STATUSES
    assert_equal %w[
      tribal_enrollment_document ihs_eligibility_record state_medicaid_record other_documentary_evidence
    ], Corvid::MedicaidExemptionRecord::BASES
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::MedicaidExemptionRecord.first }
    assert refused? { build_record.save }
    with_tenant(TENANT) do
      assert_equal 0, Corvid::MedicaidExemptionRecord.count
    end
  end

  # -- validations ----------------------------------------------------------

  test "each status is accepted when documentary evidence is cited" do
    with_tenant(TENANT) do
      Corvid::MedicaidExemptionRecord::STATUSES.each_with_index do |status, i|
        assert record(status: status, person_identifier: "#{PERSON_A}_#{i}", evidence_token: "evtok_420_s#{i}").persisted?
      end
    end
  end

  test "self_report race ethnicity and self_identification are refused as basis" do
    with_tenant(TENANT) do
      %w[self_report race ethnicity self_identification].each do |bad_basis|
        row = build_record(basis: bad_basis)
        refute row.save, bad_basis
        assert row.errors[:basis].any?
      end
    end
  end

  test "status basis evidence_token person and recorded_by are required" do
    with_tenant(TENANT) do
      %i[status basis evidence_token person_identifier recorded_by_identifier recorded_at].each do |attr|
        row = build_record
        row[attr] = nil
        refute row.save, "#{attr} nil"
        assert row.errors[attr].any?
      end
      [ "", "   " ].each do |blank|
        row = build_record(evidence_token: blank)
        refute row.save
        assert row.errors[:evidence_token].any?
      end
    end
  end

  test "recorded_at four minutes in the future is accepted" do
    with_tenant(TENANT) do
      travel_to T0 do
        assert record(recorded_at: T0 + 4.minutes, evidence_token: "evtok_420_future_ok").persisted?
      end
    end
  end

  test "recorded_at more than five minutes in the future is refused" do
    with_tenant(TENANT) do
      travel_to T0 do
        row = build_record(recorded_at: T0 + 6.minutes)
        refute row.save
        assert row.errors[:recorded_at].any?
      end
    end
  end

  test "recorded_at infinity and negative infinity are refused" do
    with_tenant(TENANT) do
      %w[infinity -infinity].each do |non_finite|
        row = build_record(recorded_at: non_finite, evidence_token: "evtok_420_nf_#{non_finite.tr('-', 'n')}")
        refute row.save, non_finite
        assert row.errors[:recorded_at].any?, non_finite
      end
    end
  end

  test "recorded_at must be on or after RECORDED_AT_FLOOR" do
    floor = Corvid::MedicaidExemptionRecord::RECORDED_AT_FLOOR
    assert_equal Time.utc(2000, 1, 1), floor

    with_tenant(TENANT) do
      row = build_record(recorded_at: Time.utc(1999, 12, 31, 23, 59, 59), evidence_token: "evtok_420_before_floor")
      refute row.save
      assert row.errors[:recorded_at].any?

      assert build_record(recorded_at: floor, evidence_token: "evtok_420_at_floor").tap(&:save!).persisted?
    end
  end

  # -- database constraints -------------------------------------------------

  test "the database rejects an unknown status or basis" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::MedicaidExemptionRecord.insert_all([ raw_row(status: "bogus") ]) }
      assert_db_rejects { Corvid::MedicaidExemptionRecord.insert_all([ raw_row(basis: "race") ]) }
      assert_equal 0, Corvid::MedicaidExemptionRecord.count
    end
  end

  test "the database rejects null person_identifier or evidence_token" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::MedicaidExemptionRecord.insert_all([ raw_row(person_identifier: nil) ]) }
      assert_db_rejects { Corvid::MedicaidExemptionRecord.insert_all([ raw_row(evidence_token: nil) ]) }
    end
  end

  test "the database rejects non-finite or pre-floor recorded_at" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::MedicaidExemptionRecord.insert_all([ raw_row(recorded_at: "infinity") ]) }
      assert_db_rejects do
        Corvid::MedicaidExemptionRecord.insert_all([ raw_row(recorded_at: Time.utc(1999, 1, 1)) ])
      end
      assert_equal 0, Corvid::MedicaidExemptionRecord.count
    end
  end

  # -- append-only and PHI --------------------------------------------------

  test "a persisted record cannot be updated or destroyed" do
    with_tenant(TENANT) do
      row = record(status: "exempt")

      assert refused? { row.update(status: "not_exempt") }
      row.status = "unknown"
      assert refused? { row.save }
      assert refused? { row.destroy }

      assert_equal "exempt", Corvid::MedicaidExemptionRecord.find(row.id).status
    end
  end

  test "instance delete and column bypass updates are refused" do
    with_tenant(TENANT) do
      row = record(status: "exempt")

      assert_raises(ActiveRecord::ReadOnlyRecord) { row.delete }
      assert Corvid::MedicaidExemptionRecord.exists?(row.id)

      assert_raises(ActiveRecord::ReadOnlyRecord) { row.update_columns(status: "not_exempt") }
      assert_equal "exempt", Corvid::MedicaidExemptionRecord.find(row.id).status

      assert_raises(ActiveRecord::ReadOnlyRecord) { row.update_column(:status, "not_exempt") }
      assert_equal "exempt", Corvid::MedicaidExemptionRecord.find(row.id).status
    end
  end

  test "person_identifier and evidence_token are filtered from inspect" do
    with_tenant(TENANT) do
      row = record
      inspected = row.inspect
      refute_includes inspected, PERSON_A
      refute_includes inspected, EVIDENCE
      assert_includes inspected, "[FILTERED]"
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "another tenant's rows are invisible" do
    with_tenant(OTHER_TENANT) { record(person_identifier: PERSON_B) }

    with_tenant(TENANT) do
      assert_equal 0, Corvid::MedicaidExemptionRecord.count
    end
  end

  # -- cross-tenant writes fail closed (corvid#420) -------------------------

  def assert_no_exemption_rows_in_either_tenant
    with_tenant(TENANT) { assert_equal 0, Corvid::MedicaidExemptionRecord.count }
    with_tenant(OTHER_TENANT) { assert_equal 0, Corvid::MedicaidExemptionRecord.count }
  end

  def cross_tenant_exemption_attrs(suffix)
    {
      tenant_identifier: OTHER_TENANT,
      person_identifier: "per_420_ct_#{suffix}",
      evidence_token: "evtok_420_ct_#{suffix}"
    }
  end

  test "refuses a new record for another tenant on save" do
    with_tenant(TENANT) do
      row = build_record(**cross_tenant_exemption_attrs("save"))
      refute row.save
      assert_includes row.errors[:tenant_identifier], "must equal the current tenant"
    end
    assert_no_exemption_rows_in_either_tenant
  end

  test "create! raises RecordInvalid for a new record for another tenant" do
    with_tenant(TENANT) do
      assert_raises(ActiveRecord::RecordInvalid) do
        build_record(**cross_tenant_exemption_attrs("create_bang")).save!
      end
    end
    assert_no_exemption_rows_in_either_tenant
  end

  test "refuses a new record for another tenant under save(validate: false)" do
    with_tenant(TENANT) do
      row = build_record(**cross_tenant_exemption_attrs("skip_val"))
      refute row.save(validate: false)
      assert_includes row.errors[:tenant_identifier], "must equal the current tenant"
    end
    assert_no_exemption_rows_in_either_tenant
  end

  test "save!(validate: false) raises RecordNotSaved for another tenant" do
    with_tenant(TENANT) do
      row = build_record(**cross_tenant_exemption_attrs("skip_val_bang"))
      error = assert_raises(ActiveRecord::RecordNotSaved) { row.save!(validate: false) }
      assert_equal row, error.record
      assert_includes row.errors[:tenant_identifier], "must equal the current tenant"
    end
    assert_no_exemption_rows_in_either_tenant
  end

  test "save(validate: false) with nil tenant_identifier writes no row" do
    with_tenant(TENANT) do
      row = build_record(person_identifier: "per_420_ct_nil_tnt", evidence_token: "evtok_420_ct_nil_tnt")
      row.tenant_identifier = nil
      assert refused? { row.save(validate: false) }
    end
    assert_no_exemption_rows_in_either_tenant
  end

  test "saves a new record with an explicit matching tenant on save" do
    with_tenant(TENANT) do
      row = build_record(
        tenant_identifier: TENANT,
        person_identifier: "per_420_ct_explicit",
        evidence_token: "evtok_420_ct_explicit"
      )
      assert row.save
      assert row.persisted?
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::MedicaidExemptionRecord.count }
    with_tenant(OTHER_TENANT) { assert_equal 0, Corvid::MedicaidExemptionRecord.count }
  end

  test "saves a new record with an explicit matching tenant under save(validate: false)" do
    with_tenant(TENANT) do
      row = build_record(
        tenant_identifier: TENANT,
        person_identifier: "per_420_ct_explicit_nv",
        evidence_token: "evtok_420_ct_explicit_nv"
      )
      assert row.save(validate: false)
      assert row.persisted?
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::MedicaidExemptionRecord.count }
    with_tenant(OTHER_TENANT) { assert_equal 0, Corvid::MedicaidExemptionRecord.count }
  end

  test "saves when tenant_identifier defaults from context on save" do
    with_tenant(TENANT) do
      row = build_record(tenant_identifier: nil, person_identifier: "per_420_ct_default", evidence_token: "evtok_420_ct_default")
      assert_nil row.tenant_identifier
      assert row.save
      assert_equal TENANT, row.tenant_identifier
      assert row.persisted?
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::MedicaidExemptionRecord.count }
    with_tenant(OTHER_TENANT) { assert_equal 0, Corvid::MedicaidExemptionRecord.count }
  end


  # -- status_for -----------------------------------------------------------

  test "status_for with no row returns unknown no_record and never not_exempt" do
    with_tenant(TENANT) do
      result = Corvid::MedicaidExemptionRecord.status_for(PERSON_A)
      assert_equal "unknown", result.value
      assert_equal :no_record, result.reason
      assert_nil result.record
      refute result.exempt?
    end
  end

  test "status_for normalises the person identifier" do
    with_tenant(TENANT) do
      record(status: "not_exempt")

      result = Corvid::MedicaidExemptionRecord.status_for(:per_420_a)
      assert_equal "not_exempt", result.value
      assert_equal :recorded, result.reason
    end
  end

  test "status_for uses the latest recorded_at breaking ties by id" do
    with_tenant(TENANT) do
      record(status: "exempt", recorded_at: T0, evidence_token: "evtok_420_1")
      record(status: "not_exempt", recorded_at: T0, evidence_token: "evtok_420_2")
      later_exempt = record(status: "exempt", recorded_at: T0 + 1.day, evidence_token: "evtok_420_3")

      result = Corvid::MedicaidExemptionRecord.status_for(PERSON_A)
      assert_equal "exempt", result.value
      assert_equal :recorded, result.reason
      assert_equal later_exempt.id, result.record.id
      assert result.exempt?
    end
  end

  test "status_for breaks a recorded_at tie by the higher id" do
    with_tenant(TENANT) do
      record(status: "exempt", person_identifier: PERSON_A, recorded_at: T0, evidence_token: "evtok_420_tie_1")
      second_a = record(
        status: "not_exempt", person_identifier: PERSON_A, recorded_at: T0, evidence_token: "evtok_420_tie_2"
      )

      result_a = Corvid::MedicaidExemptionRecord.status_for(PERSON_A)
      assert_equal "not_exempt", result_a.value
      assert_equal second_a.id, result_a.record.id

      record(status: "not_exempt", person_identifier: PERSON_B, recorded_at: T0, evidence_token: "evtok_420_tie_3")
      second_b = record(
        status: "exempt", person_identifier: PERSON_B, recorded_at: T0, evidence_token: "evtok_420_tie_4"
      )

      result_b = Corvid::MedicaidExemptionRecord.status_for(PERSON_B)
      assert_equal "exempt", result_b.value
      assert_equal second_b.id, result_b.record.id
    end
  end

  test "status_for ignores a row with older recorded_at even if inserted later" do
    with_tenant(TENANT) do
      record(status: "exempt", recorded_at: T0 + 2.days, evidence_token: "evtok_420_newer")
      record(status: "not_exempt", recorded_at: T0, evidence_token: "evtok_420_older")

      result = Corvid::MedicaidExemptionRecord.status_for(PERSON_A)
      assert_equal "exempt", result.value
      assert result.exempt?
    end
  end

  test "status_for does not see another tenant's row for the same person" do
    with_tenant(OTHER_TENANT) do
      record(person_identifier: PERSON_A, status: "exempt")
    end

    with_tenant(TENANT) do
      result = Corvid::MedicaidExemptionRecord.status_for(PERSON_A)
      assert_equal "unknown", result.value
      assert_equal :no_record, result.reason
    end
  end

  test "status_for raises ArgumentError for blank person_identifier" do
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::MedicaidExemptionRecord.status_for(nil) }
      assert_raises(ArgumentError) { Corvid::MedicaidExemptionRecord.status_for("") }
      assert_raises(ArgumentError) { Corvid::MedicaidExemptionRecord.status_for("   ") }
    end
  end

  # -- person_identifier normalised on write (corvid#420 round 3) -----------

  test "person_identifier is stripped before save" do
    with_tenant(TENANT) do
      row = record(person_identifier: "  #{PERSON_PAD}  ", evidence_token: "evtok_420_pad")
      reloaded = Corvid::MedicaidExemptionRecord.find(row.id)
      assert_equal PERSON_PAD, reloaded.person_identifier
    end
  end

  test "status_for returns recorded for saved padded identifier and for padded lookups" do
    with_tenant(TENANT) do
      record(person_identifier: "  #{PERSON_PAD}  ", evidence_token: "evtok_420_pad_lu")

      assert_equal :recorded, Corvid::MedicaidExemptionRecord.status_for(PERSON_PAD).reason
      assert_equal :recorded, Corvid::MedicaidExemptionRecord.status_for(" #{PERSON_PAD} ").reason
    end
  end

  test "whitespace-only person_identifier is refused on save" do
    with_tenant(TENANT) do
      row = build_record(person_identifier: "   ", evidence_token: "evtok_420_ws_only")
      refute row.save
      assert row.errors[:person_identifier].any?
    end
  end

  test "the database rejects btrim-violating person_identifier" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::MedicaidExemptionRecord.insert_all([ raw_row(person_identifier: " per_420_raw") ]) }
      assert_db_rejects { Corvid::MedicaidExemptionRecord.insert_all([ raw_row(person_identifier: "") ]) }
    end
  end

  # -- recorded_at zoned moment (same rules as ReferralContactAttempt#attempted_at) -

  RECORDED_AT_REFUSED = [
    Date.new(2026, 6, 1),
    "2026-06-01",
    "2026-06-01T09:00:00",
    "06/01/2026 09:00",
    "2026-02-30T09:00:00Z"
  ].freeze

  RECORDED_AT_REFUSED.each do |value|
    test "refuses recorded_at #{value.inspect} with an error on recorded_at" do
      with_tenant(TENANT) do
        row = build_record(recorded_at: value, evidence_token: "evtok_420_rat_#{value.object_id}")
        refute row.save, value.inspect
        assert row.errors[:recorded_at].any?, value.inspect
      end
    end
  end

  test "accepts zoned ISO strings Time and TimeWithZone for recorded_at" do
    with_tenant(TENANT) do
      travel_to T0 + 1.day do
        [
          [ "2026-06-01T09:00:00Z", Time.utc(2026, 6, 1, 9, 0, 0) ],
          [ "2026-06-01T04:00:00-05:00", Time.utc(2026, 6, 1, 9, 0, 0) ],
          [ Time.utc(2026, 6, 1, 9, 0, 0), Time.utc(2026, 6, 1, 9, 0, 0) ],
          [ Time.zone.local(2026, 6, 1, 4, 0, 0), Time.zone.local(2026, 6, 1, 4, 0, 0) ]
        ].each do |input, expected|
          row = record(recorded_at: input, evidence_token: "evtok_420_rat_ok_#{input.object_id}")
          assert_equal expected.utc, Corvid::MedicaidExemptionRecord.find(row.id).recorded_at.utc
        end
      end
    end
  end

  # -- whitespace-only CHECK gap (corvid#420) -------------------------------

  NBSP = "\u00A0"
  IDEO_SPACE = "\u3000"
  EM_SPACE = "\u2003"
  PERSON_RAW = "per_420_raw"
  PERSON_NBSP = "per_420_nbsp"

  WHITESPACE_ONLY_EVIDENCE_TOKENS = {
    "tab" => "\t",
    "lf" => "\n",
    "crlf" => "\r\n",
    "form_feed" => "\f",
    "vertical_tab" => "\v",
    "spaces_and_tab" => " \t ",
    "nbsp" => NBSP,
    "ideographic_space" => IDEO_SPACE,
    "em_space" => EM_SPACE
  }.freeze

  WHITESPACE_VIOLATING_PERSON_IDENTIFIERS = {
    "tab_only" => "\t",
    "leading_tab" => "\t#{PERSON_RAW}",
    "trailing_lf" => "#{PERSON_RAW}\n",
    "leading_nbsp" => "#{NBSP}#{PERSON_RAW}",
    "trailing_ideographic_space" => "#{PERSON_RAW}#{IDEO_SPACE}",
    "nbsp_only" => NBSP
  }.freeze

  WHITESPACE_ONLY_EVIDENCE_TOKENS.each do |label, token|
    test "the database rejects whitespace-only evidence_token #{label}" do
      with_tenant(TENANT) do
        assert_db_rejects do
          Corvid::MedicaidExemptionRecord.insert_all([ raw_row(evidence_token: token) ])
        end
        assert_equal 0, Corvid::MedicaidExemptionRecord.count
      end
    end
  end

  test "status_for stays unknown after a raw exempt insert with tab-only evidence_token" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::MedicaidExemptionRecord.insert_all([ raw_row(evidence_token: "\t") ])
      end

      result = Corvid::MedicaidExemptionRecord.status_for(PERSON_A)
      assert_equal "unknown", result.value
      assert_equal :no_record, result.reason
      refute result.exempt?
    end
  end

  WHITESPACE_VIOLATING_PERSON_IDENTIFIERS.each do |label, person_identifier|
    test "the database rejects raw person_identifier #{label}" do
      with_tenant(TENANT) do
        assert_db_rejects do
          Corvid::MedicaidExemptionRecord.insert_all([ raw_row(person_identifier: person_identifier) ])
        end
        assert_equal 0, Corvid::MedicaidExemptionRecord.count
      end
    end
  end

  test "a raw insert_all of a fully valid exemption row succeeds" do
    with_tenant(TENANT) do
      Corvid::MedicaidExemptionRecord.insert_all([
        raw_row(person_identifier: "per_420_raw_ok", evidence_token: "evtok_420_raw_ok")
      ])
      assert_equal 1, Corvid::MedicaidExemptionRecord.count
    end
  end

  test "the database accepts evidence_token with interior spaces and tabs" do
    with_tenant(TENANT) do
      Corvid::MedicaidExemptionRecord.insert_all([
        raw_row(person_identifier: "per_420_int_tok", evidence_token: "evtok 420\tb")
      ])
      assert_equal 1, Corvid::MedicaidExemptionRecord.count
    end
  end

  test "model save strips nbsp and ideographic space from person_identifier" do
    with_tenant(TENANT) do
      row = record(
        person_identifier: "#{NBSP}#{PERSON_NBSP}#{IDEO_SPACE}",
        evidence_token: "evtok_420_nbsp_save"
      )
      assert_equal PERSON_NBSP, Corvid::MedicaidExemptionRecord.find(row.id).person_identifier
    end
  end

  test "status_for and current_for find a row saved after nbsp-padded person_identifier" do
    with_tenant(TENANT) do
      saved = record(
        person_identifier: "#{NBSP}#{PERSON_NBSP}#{IDEO_SPACE}",
        evidence_token: "evtok_420_nbsp_lu"
      )

      result = Corvid::MedicaidExemptionRecord.status_for("#{NBSP}#{PERSON_NBSP} ")
      assert_equal :recorded, result.reason
      assert_equal saved.id, result.record.id

      current = Corvid::MedicaidExemptionRecord.current_for([ "#{PERSON_NBSP}#{IDEO_SPACE}" ])
      assert_equal saved.id, current[PERSON_NBSP].id
    end
  end

  { "tab" => "\t", "nbsp" => NBSP }.each do |label, token|
    test "model save refuses #{label}-only evidence_token with a validation error" do
      with_tenant(TENANT) do
        row = build_record(evidence_token: token)
        refute row.save
        assert row.errors[:evidence_token].any?
      end
    end
  end

  # Invisible format characters (Unicode Cf) are not whitespace, so they pass
  # blank? and a White_Space-only check, yet cite nothing.
  NO_ALNUM_EVIDENCE_TOKENS = {
    "zero_width_space" => "\u200B",
    "byte_order_mark" => "\uFEFF",
    "word_joiner" => "\u2060",
    "soft_hyphen" => "\u00AD",
    "punctuation_only" => "-_.",
    "zwsp_and_tab" => "\u200B\t\uFEFF"
  }.freeze

  NO_ALNUM_EVIDENCE_TOKENS.each do |label, token|
    test "the database rejects evidence_token with no letter or digit #{label}" do
      with_tenant(TENANT) do
        assert_db_rejects do
          Corvid::MedicaidExemptionRecord.insert_all([ raw_row(evidence_token: token) ])
        end
        assert_equal "unknown", Corvid::MedicaidExemptionRecord.status_for(PERSON_A).value
      end
    end

    test "model save refuses evidence_token with no letter or digit #{label}" do
      with_tenant(TENANT) do
        row = build_record(evidence_token: token)
        refute row.save
        assert row.errors[:evidence_token].any?
      end
    end
  end
end
