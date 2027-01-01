# frozen_string_literal: true

require "test_helper"

class Corvid::CaseTest < ActiveSupport::TestCase
  TEST_TENANT = "tnt_test"
  OTHER_TENANT = "tnt_other"

  test "table is corvid_cases" do
    assert_equal "corvid_cases", Corvid::Case.table_name
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::Case.first
    end
  end

  test "tenant_identifier validation is registered" do
    # The TenantScoped concern declares: validates :tenant_identifier, presence: true
    validators = Corvid::Case.validators_on(:tenant_identifier)
    assert validators.any? { |v| v.is_a?(ActiveRecord::Validations::PresenceValidator) },
           "Corvid::Case should validate tenant_identifier presence"
  end

  test "auto-assigns tenant_identifier from context" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_test_001")
      assert_equal TEST_TENANT, kase.tenant_identifier
    end
  end

  test "queries scoped to current tenant" do
    with_tenant(TEST_TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_a")
    end
    with_tenant(OTHER_TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_b")
    end

    with_tenant(TEST_TENANT) do
      patients = Corvid::Case.pluck(:patient_identifier)
      assert_includes patients, "pt_a"
      refute_includes patients, "pt_b"
    end
  end

  test "for_facility scope filters within tenant" do
    with_tenant(TEST_TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_a", facility_identifier: "fac_1")
      Corvid::Case.create!(patient_identifier: "pt_b", facility_identifier: "fac_2")

      facility_1 = Corvid::Case.for_facility("fac_1").pluck(:patient_identifier)
      assert_equal [ "pt_a" ], facility_1
    end
  end

  test "all_facilities_in_tenant returns all" do
    with_tenant(TEST_TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_a", facility_identifier: "fac_1")
      Corvid::Case.create!(patient_identifier: "pt_b", facility_identifier: "fac_2")

      assert_equal 2, Corvid::Case.all_facilities_in_tenant.count
    end
  end

  test "patient returns PatientReference from adapter" do
    Corvid.adapter.add_patient("pt_test_002", display_name: "TEST,PATIENT 002", dob: Date.new(1980, 1, 1), sex: "F", ssn_last4: "0002")
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_test_002")
      assert_instance_of Corvid::PatientReference, kase.patient
      assert_equal "TEST,PATIENT 002", kase.patient.display_name
    end
  end

  test "patient returns nil for unknown identifier" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_nonexistent")
      assert_nil kase.patient
    end
  end

  test "display_name falls back to adapter when no cache" do
    Corvid.adapter.add_patient("pt_test_003", display_name: "TEST,PATIENT 003", dob: nil, sex: nil, ssn_last4: nil)
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_test_003")
      assert_equal "TEST,PATIENT 003", kase.display_name
    end
  end

  test "display_name returns Unknown Patient when no patient and no cache" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_nonexistent")
      assert_equal "Unknown Patient", kase.display_name
    end
  end

  test "no notes column at rest (notes_token instead)" do
    columns = Corvid::Case.column_names
    refute_includes columns, "notes"
    assert_includes columns, "notes_token"
  end

  # -- Status enum -----------------------------------------------------------

  test "defaults to active status" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_status_test")
      assert kase.active?
    end
  end

  test "can transition to inactive" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_inactive")
      kase.inactive!
      assert kase.inactive?
    end
  end

  test "can transition to closed" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_closed")
      kase.closed!
      assert kase.closed?
    end
  end

  # -- Associations ----------------------------------------------------------

  test "has many prc_referrals" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_assoc_ref")
      assert_respond_to kase, :prc_referrals
    end
  end

  test "has many tasks" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_assoc_task")
      assert_respond_to kase, :tasks
    end
  end

  test "belongs to care_team (optional)" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_no_team")
      assert_nil kase.care_team
    end
  end

  # -- Patient display name: resolved, never stored --------------------------
  #
  # These three tests previously asserted that a case COULD store a cached
  # patient name and DOB, and that cache_patient_data! wrote them. The columns
  # and the method are gone (ADR 0003: no corvid_* table holds a patient name
  # or date of birth), so the tests now assert the opposite — that the engine
  # has nowhere to put one.

  test "a case cannot store a cached patient name" do
    with_tenant(TEST_TENANT) do
      assert_raises(ActiveModel::UnknownAttributeError) do
        Corvid::Case.create!(patient_identifier: "pt_cache", patient_name_cached: "John Smith")
      end
    end
  end

  test "a case cannot store a cached patient dob" do
    with_tenant(TEST_TENANT) do
      assert_raises(ActiveModel::UnknownAttributeError) do
        Corvid::Case.create!(patient_identifier: "pt_dob", patient_dob_cached: Date.parse("1980-05-15"))
      end
    end
  end

  test "display_name resolves through the adapter and is not persisted" do
    Corvid.adapter.add_patient("pt_display", display_name: "CACHE,TEST", dob: Date.new(1985, 6, 15), sex: "M", ssn_last4: "1234")
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_display")
      assert_equal "CACHE,TEST", kase.display_name

      # The name came from the adapter, so it must not appear in the row.
      row = Corvid::Case.connection.select_one(
        "SELECT * FROM corvid_cases WHERE id = #{kase.id}"
      )
      refute(row.values.any? { |v| v.to_s.include?("CACHE,TEST") },
        "a patient name reached the corvid_cases row: #{row.inspect}")
    end
  end

  test "display_name degrades to a placeholder when the patient cannot be resolved" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_not_in_adapter")
      assert_equal "Unknown Patient", kase.display_name
    end
  end

  test "display_name ignores blank adapter display_name and uses Unknown Patient placeholder" do
    Corvid.adapter.add_patient("pt_blank_name", display_name: "", dob: nil, sex: nil, ssn_last4: nil)
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_blank_name")
      assert_equal "Unknown Patient", kase.display_name
    end
  end

  test "display_name ignores whitespace-only adapter display_name and uses Unknown Patient placeholder" do
    Corvid.adapter.add_patient("pt_ws_name", display_name: "   ", dob: nil, sex: nil, ssn_last4: nil)
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_ws_name")
      assert_equal "Unknown Patient", kase.display_name
    end
  end

  # -- program_case? ---------------------------------------------------------
  #
  # Program identity lives on CaseProgram, not on Case. A Case is a person's
  # workflow record; CaseProgram is the enrollment in a specific program.

  test "program_case? returns true when a CaseProgram is associated" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_prog")
      Corvid::CaseProgram.create!(
        case: kase, program_code: "hep_b",
        enrollment_date: Date.current
      )
      assert kase.program_case?
    end
  end

  test "program_case? returns false when no CaseProgram is associated" do
    with_tenant(TEST_TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_no_prog")
      refute kase.program_case?
    end
  end

  test "program_type column has been removed from corvid_cases" do
    refute_includes Corvid::Case.column_names, "program_type",
                    "program_type semantics moved to CaseProgram in #260"
  end

  # -- for_program scope ------------------------------------------------------

  test "for_program scope returns cases enrolled in the given program" do
    with_tenant(TEST_TENANT) do
      enrolled = Corvid::Case.create!(patient_identifier: "pt_tb_enrolled")
      Corvid::CaseProgram.create!(
        case: enrolled, program_code: "tb",
        enrollment_date: Date.current
      )
      Corvid::Case.create!(patient_identifier: "pt_unenrolled")

      results = Corvid::Case.for_program("tb")
      assert_includes results, enrolled
      assert_equal 1, results.count
    end
  end

  # -- Unscoped ---------------------------------------------------------------

  test "unscoped returns all cases" do
    with_tenant(TEST_TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_us_a")
    end
    with_tenant(OTHER_TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_us_b")
    end

    all_cases = Corvid::Case.unscoped.all
    patients = all_cases.pluck(:patient_identifier)
    assert_includes patients, "pt_us_a"
    assert_includes patients, "pt_us_b"
  end

  # -- patient(adapter:) and display_name(adapter:) injection (#264) --------

  class RecordingPatientAdapter
    attr_reader :calls

    def initialize(return_value)
      @return_value = return_value
      @calls = []
    end

    def find_patient(patient_identifier)
      @calls << [ :find_patient, patient_identifier ]
      @return_value
    end
  end

  test "patient(adapter:) routes find_patient through the injected adapter" do
    patient_ref = Corvid::PatientReference.new(
      identifier: "pt_case_inj", display_name: "SYN,INJECTED", dob: nil, sex: nil, ssn_last4: nil
    )
    injected = RecordingPatientAdapter.new(patient_ref)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_case_inj")

        assert_equal patient_ref, kase.patient(adapter: injected)
        assert_equal [ [ :find_patient, "pt_case_inj" ] ], injected.calls
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "patient memoization is scoped per adapter, not shared across adapters" do
    ref_a = Corvid::PatientReference.new(
      identifier: "pt_memo", display_name: "SYN,ADAPTER A", dob: nil, sex: nil, ssn_last4: nil
    )
    ref_b = Corvid::PatientReference.new(
      identifier: "pt_memo", display_name: "SYN,ADAPTER B", dob: nil, sex: nil, ssn_last4: nil
    )
    adapter_a = RecordingPatientAdapter.new(ref_a)
    adapter_b = RecordingPatientAdapter.new(ref_b)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_memo")

        assert_equal ref_a, kase.patient(adapter: adapter_a)
        assert_equal ref_b, kase.patient(adapter: adapter_b),
                     "second adapter must win; memoization must not leak across adapters"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "patient(adapter:) memoizes per adapter instance" do
    ref = Corvid::PatientReference.new(
      identifier: "pt_once", display_name: "SYN,ONCE", dob: nil, sex: nil, ssn_last4: nil
    )
    injected = RecordingPatientAdapter.new(ref)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_once")

        kase.patient(adapter: injected)
        kase.patient(adapter: injected)
        assert_equal 1, injected.calls.size,
                     "find_patient should run once per adapter instance when memoized"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "display_name(adapter:) resolves through the injected adapter" do
    patient_ref = Corvid::PatientReference.new(
      identifier: "pt_disp_inj", display_name: "SYN,DISPLAY INJ", dob: nil, sex: nil, ssn_last4: nil
    )
    injected = RecordingPatientAdapter.new(patient_ref)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_disp_inj")

        assert_equal "SYN,DISPLAY INJ", kase.display_name(adapter: injected)
        assert_equal [ [ :find_patient, "pt_disp_inj" ] ], injected.calls
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "display_name(adapter:) returns Unknown Patient when injected adapter finds no patient" do
    injected = RecordingPatientAdapter.new(nil)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_disp_nil")

        assert_equal "Unknown Patient", kase.display_name(adapter: injected)
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  # -- patient(adapter:) memo hygiene (round 2, #264) ------------------------

  class IdentifierEchoPatientAdapter
    attr_reader :calls

    def initialize
      @calls = []
    end

    def find_patient(patient_identifier)
      @calls << [ :find_patient, patient_identifier ]
      Corvid::PatientReference.new(
        identifier: patient_identifier,
        display_name: "SYN,#{patient_identifier}",
        dob: nil, sex: nil, ssn_last4: nil
      )
    end
  end

  test "dup does not share patient memo hash across copies" do
    miss = RecordingPatientAdapter.new(nil)
    echo = IdentifierEchoPatientAdapter.new
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        orig = Corvid::Case.create!(patient_identifier: "pt_dup_a")
        assert_nil orig.patient(adapter: miss)

        copy = orig.dup
        copy.patient_identifier = "pt_dup_b"
        assert_equal "pt_dup_b", copy.patient(adapter: echo).identifier

        orig_ref = orig.patient(adapter: echo)
        assert_equal "pt_dup_a", orig_ref.identifier,
                     "orig must resolve pt_dup_a, not leak copy's memoized pt_dup_b"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "patient memo retains at most one resolved patient per case" do
    ref_a = Corvid::PatientReference.new(
      identifier: "pt_single_slot", display_name: "SYN,SLOT A", dob: nil, sex: nil, ssn_last4: nil
    )
    ref_b = Corvid::PatientReference.new(
      identifier: "pt_single_slot", display_name: "SYN,SLOT B", dob: nil, sex: nil, ssn_last4: nil
    )
    adapter_a = RecordingPatientAdapter.new(ref_a)
    adapter_b = RecordingPatientAdapter.new(ref_b)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_single_slot")

        assert_equal ref_a, kase.patient(adapter: adapter_a)
        assert_equal ref_b, kase.patient(adapter: adapter_b)
        assert_equal ref_a, kase.patient(adapter: adapter_a)

        assert_equal 2, adapter_a.calls.size,
                     "only the most recent (adapter, identifier) pair is memoized; prior slot is discarded"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "patient(adapter:) does not cache a nil find_patient result" do
    injected = RecordingPatientAdapter.new(nil)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_nil_no_cache")

        assert_nil kase.patient(adapter: injected)
        assert_nil kase.patient(adapter: injected)
        assert_equal 2, injected.calls.size,
                     "nil must not be memoized; find_patient runs on every call"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "patient without adapter follows Corvid.adapter when the global changes" do
    ref_a = Corvid::PatientReference.new(
      identifier: "pt_global_a", display_name: "SYN,GLOBAL A", dob: nil, sex: nil, ssn_last4: nil
    )
    ref_b = Corvid::PatientReference.new(
      identifier: "pt_global_b", display_name: "SYN,GLOBAL B", dob: nil, sex: nil, ssn_last4: nil
    )
    adapter_a = RecordingPatientAdapter.new(ref_a)
    adapter_b = RecordingPatientAdapter.new(ref_b)
    previous = Corvid.adapter
    begin
      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_global_switch")

        Corvid.configure { |c| c.adapter = adapter_a }
        assert_equal ref_a, kase.patient

        Corvid.configure { |c| c.adapter = adapter_b }
        assert_equal ref_b, kase.patient,
                     "default patient resolution must use the current global adapter, not a stale memo"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "changing patient_identifier re-resolves patient with the same adapter" do
    echo = IdentifierEchoPatientAdapter.new
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_id_first")
        first_ref = kase.patient(adapter: echo)
        assert_equal "pt_id_first", first_ref.identifier
        assert_equal 1, echo.calls.size

        kase.patient_identifier = "pt_id_second"
        second_ref = kase.patient(adapter: echo)
        assert_equal "pt_id_second", second_ref.identifier
        assert_equal 2, echo.calls.size,
                     "identifier change must invalidate memo and call find_patient again"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  # -- patient(adapter:) memo cleared by nil or failed lookups and identifier changes (review thread, #264)

  class ProgrammablePatientAdapter
    attr_reader :calls

    def initialize(answers = {})
      @answers = answers.dup
      @raises = {}
      @calls = []
    end

    def answer(patient_identifier, value)
      @raises.delete(patient_identifier)
      @answers[patient_identifier] = value
    end

    def answer_raise(patient_identifier, error)
      @raises[patient_identifier] = error
    end

    def find_patient(patient_identifier)
      @calls << [ :find_patient, patient_identifier ]
      raise @raises[patient_identifier] if @raises.key?(patient_identifier)

      @answers[patient_identifier]
    end
  end

  class MemoLookupFailed < StandardError; end

  test "nil lookup clears the patient memo (A -> B nil -> A re-queries)" do
    ref_a = Corvid::PatientReference.new(
      identifier: "pt_memo_a", display_name: "SYN,MEMO A", dob: nil, sex: nil, ssn_last4: nil
    )
    ref_a2 = Corvid::PatientReference.new(
      identifier: "pt_memo_a", display_name: "SYN,MEMO A2", dob: nil, sex: nil, ssn_last4: nil
    )
    source = ProgrammablePatientAdapter.new("pt_memo_a" => ref_a, "pt_memo_b" => nil)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_memo_a")
        assert_equal ref_a, kase.patient(adapter: source)

        kase.patient_identifier = "pt_memo_b"
        assert_nil kase.patient(adapter: source)

        source.answer("pt_memo_a", ref_a2)
        kase.patient_identifier = "pt_memo_a"
        result = kase.patient(adapter: source)

        assert_equal [
          [ :find_patient, "pt_memo_a" ],
          [ :find_patient, "pt_memo_b" ],
          [ :find_patient, "pt_memo_a" ]
        ], source.calls,
                     "a nil lookup must clear the memo, so returning to pt_memo_a queries the adapter again"
        assert_equal ref_a2, result,
                     "a nil lookup must clear the memo; the stale pt_memo_a reference must not come back"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "failed lookup clears the patient memo (A -> B raises -> A re-queries)" do
    ref_a = Corvid::PatientReference.new(
      identifier: "pt_memo_raise_a", display_name: "SYN,RAISE A", dob: nil, sex: nil, ssn_last4: nil
    )
    ref_a2 = Corvid::PatientReference.new(
      identifier: "pt_memo_raise_a", display_name: "SYN,RAISE A2", dob: nil, sex: nil, ssn_last4: nil
    )
    source = ProgrammablePatientAdapter.new("pt_memo_raise_a" => ref_a)
    source.answer_raise("pt_memo_raise_b", MemoLookupFailed.new("synthetic lookup failure"))
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_memo_raise_a")
        assert_equal ref_a, kase.patient(adapter: source)

        kase.patient_identifier = "pt_memo_raise_b"
        assert_raises(MemoLookupFailed) { kase.patient(adapter: source) }

        source.answer("pt_memo_raise_a", ref_a2)
        kase.patient_identifier = "pt_memo_raise_a"
        result = kase.patient(adapter: source)

        assert_equal [
          [ :find_patient, "pt_memo_raise_a" ],
          [ :find_patient, "pt_memo_raise_b" ],
          [ :find_patient, "pt_memo_raise_a" ]
        ], source.calls,
                     "a failed lookup must clear the memo, so returning to pt_memo_raise_a queries the adapter again"
        assert_equal ref_a2, result,
                     "a failed lookup must clear the memo; the stale pt_memo_raise_a reference must not come back"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  test "nil lookup for the same identifier drops the memoized patient" do
    ref_a = Corvid::PatientReference.new(
      identifier: "pt_memo_same", display_name: "SYN,SAME A", dob: nil, sex: nil, ssn_last4: nil
    )
    ref_a2 = Corvid::PatientReference.new(
      identifier: "pt_memo_same", display_name: "SYN,SAME A2", dob: nil, sex: nil, ssn_last4: nil
    )
    adapter_a = ProgrammablePatientAdapter.new("pt_memo_same" => ref_a)
    adapter_b = ProgrammablePatientAdapter.new("pt_memo_same" => nil)
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_memo_same")
        assert_equal ref_a, kase.patient(adapter: adapter_a)
        assert_nil kase.patient(adapter: adapter_b)

        adapter_a.answer("pt_memo_same", ref_a2)
        result = kase.patient(adapter: adapter_a)

        assert_equal 2, adapter_a.calls.size,
                     "a nil lookup must clear the memo, so adapter A is queried again"
        assert_equal ref_a2, result,
                     "a nil lookup must clear the memo; adapter A's stale reference must not come back"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  class SnapshotIdentifierEchoPatientAdapter < IdentifierEchoPatientAdapter
    def find_patient(patient_identifier)
      super(patient_identifier.dup)
    end
  end

  test "in-place mutation of patient_identifier re-resolves the patient" do
    echo = SnapshotIdentifierEchoPatientAdapter.new
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: +"pt_memo_inplace")
        assert_equal "pt_memo_inplace", kase.patient(adapter: echo).identifier

        kase.patient_identifier << "_x"
        result = kase.patient(adapter: echo)

        assert_equal "pt_memo_inplace_x", result.identifier,
                     "an in-place identifier change must not return the patient memoized for the old identifier"
        assert_equal [
          [ :find_patient, "pt_memo_inplace" ],
          [ :find_patient, "pt_memo_inplace_x" ]
        ], echo.calls,
                     "an in-place identifier change must invalidate the memo and call find_patient again"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  class ArgumentMutatingPatientAdapter
    attr_reader :calls

    def initialize
      @calls = []
    end

    def find_patient(id)
      asked = id.dup
      @calls << asked
      reference = Corvid::PatientReference.new(
        identifier: asked, display_name: "SYN,ARGMUT", dob: nil, sex: nil, ssn_last4: nil
      )
      id << "_mut"
      reference
    end
  end

  test "adapter mutating its argument cannot key the memo to another identifier" do
    adapter = ArgumentMutatingPatientAdapter.new
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: +"pt_memo_argmut")
        assert_equal "pt_memo_argmut", kase.patient(adapter: adapter).identifier

        result = kase.patient(adapter: adapter)

        unless result.nil?
          assert_equal kase.patient_identifier, result.identifier,
                       "the memo must not return a reference for an identifier other than the current one"
        end
        assert_equal "pt_memo_argmut", kase.patient_identifier,
                     "the adapter must not be able to mutate the record's patient_identifier"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  class ReassigningDuringLookupPatientAdapter
    attr_reader :calls

    def initialize(&on_first_lookup)
      @on_first_lookup = on_first_lookup
      @calls = []
    end

    def find_patient(id)
      asked = id.dup
      @calls << asked
      if @on_first_lookup
        callback = @on_first_lookup
        @on_first_lookup = nil
        callback.call
      end
      Corvid::PatientReference.new(
        identifier: asked, display_name: "SYN,DURING", dob: nil, sex: nil, ssn_last4: nil
      )
    end
  end

  test "identifier reassigned during lookup does not key the memo to the new identifier" do
    kase = nil
    adapter = ReassigningDuringLookupPatientAdapter.new { kase.patient_identifier = "pt_memo_during_b" }
    previous = Corvid.adapter
    begin
      Corvid.configure { |c| c.adapter = poison_global_adapter }

      with_tenant(TEST_TENANT) do
        kase = Corvid::Case.create!(patient_identifier: "pt_memo_during_a")
        kase.patient(adapter: adapter)

        result = kase.patient(adapter: adapter)

        assert_equal "pt_memo_during_b", result.identifier,
                     "a reference resolved for the old identifier must not be memoized under the new one"
        assert_equal [ "pt_memo_during_a", "pt_memo_during_b" ], adapter.calls,
                     "the adapter must be asked again for the identifier assigned during the lookup"
      end
    ensure
      Corvid.configure { |c| c.adapter = previous }
    end
  end

  def poison_global_adapter
    Object.new.tap do |o|
      def o.method_missing(name, *_a, **_kw)
        raise Minitest::Assertion, "Corvid.adapter (the global) was used unexpectedly: ##{name}"
      end

      def o.respond_to_missing?(_n, _p = false)
        true
      end
    end
  end
end
