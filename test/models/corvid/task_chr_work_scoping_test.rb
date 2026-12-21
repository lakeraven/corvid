# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# corvid#901 review-thread amendment: Corvid::Task.record_chr_work! takes its
# scoping only from the taskable Case.
#
# 1. An omitted task_type keyword is the same as task_type: nil: the system
#    could not determine the type, so it raises InvalidTaskType with reason
#    :could_not_determine (not Ruby's missing-keyword ArgumentError) and
#    creates no row.
# 2. tenant_identifier, facility_identifier, taskable_id, taskable_type (and a
#    String "taskable") are not the caller's to set through attrs, whether the
#    key is a Symbol or a String and whether or not the value matches the Case.
#    Such a call raises ArgumentError (not InvalidTaskType) and creates no row
#    in any tenant.
# 3. The created task's tenant and facility equal the Case's.
# 4. A taskable whose tenant is not the current tenant context fails closed
#    with ArgumentError (not InvalidTaskType) and creates no row.
#
# All identifiers below are synthetic.
class Corvid::TaskChrWorkScopingTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT_A = "tnt_chr_scoping_a"
  TENANT_B = "tnt_chr_scoping_b"
  FACILITY_A = "fac_chr_scoping_a"
  FACILITY_OTHER = "fac_chr_scoping_other"

  # -- 1. Omitted task_type keyword ---------------------------------------------

  test "record_chr_work! without a task_type keyword raises could_not_determine and creates no row" do
    with_tenant(TENANT_A) do
      kase = create_case
      before = Corvid::Task.unscoped.count
      error = assert_raises(Corvid::Task::InvalidTaskType) do
        Corvid::Task.record_chr_work!(taskable: kase, description: "Visit")
      end
      assert_equal :could_not_determine, error.reason
      assert_equal before, Corvid::Task.unscoped.count
    end
  end

  # -- 2. Scoping keys in attrs are rejected ------------------------------------

  # Each entry: [key, label, lambda(kase, other_case) => value].
  # "same" values name the Case's own scope (still rejected); "other" values
  # name a different synthetic tenant, facility or record.
  SCOPING_OVERRIDES = [
    [ "tenant_identifier", "same tenant", ->(_kase, _other) { TENANT_A } ],
    [ "tenant_identifier", "other tenant", ->(_kase, _other) { TENANT_B } ],
    [ "facility_identifier", "same facility", ->(kase, _other) { kase.facility_identifier } ],
    [ "facility_identifier", "other facility", ->(_kase, _other) { FACILITY_OTHER } ],
    [ "taskable_id", "same case id", ->(kase, _other) { kase.id } ],
    [ "taskable_id", "other-tenant case id", ->(_kase, other) { other.id } ],
    [ "taskable_type", "same type", ->(_kase, _other) { "Corvid::Case" } ],
    [ "taskable_type", "other type", ->(_kase, _other) { "Corvid::PrcReferral" } ]
  ].freeze

  SCOPING_OVERRIDES.each do |key, label, value_for|
    [ :symbol, :string ].each do |form|
      test "record_chr_work! rejects #{form} key #{key} (#{label}) in attrs and creates no row" do
        other_case = with_tenant(TENANT_B) { create_case(facility_identifier: FACILITY_OTHER) }
        with_tenant(TENANT_A) do
          kase = create_case
          attr_key = form == :symbol ? key.to_sym : key
          value = value_for.call(kase, other_case)
          assert_rejected_override(kase, attr_key => value)
        end
      end
    end
  end

  test "record_chr_work! rejects String key taskable naming the same case and creates no row" do
    with_tenant(TENANT_A) do
      kase = create_case
      assert_rejected_override(kase, "taskable" => kase)
    end
  end

  test "record_chr_work! rejects String key taskable naming another tenant's case and creates no row" do
    other_id = with_tenant(TENANT_B) { create_case(facility_identifier: FACILITY_OTHER).id }
    with_tenant(TENANT_A) do
      kase = create_case
      other_case = Corvid::Case.unscoped.find(other_id)
      assert_rejected_override(kase, "taskable" => other_case)
    end
  end

  # -- 3. Tenant and facility come from the Case --------------------------------

  test "record_chr_work! sets the task tenant to the case tenant" do
    with_tenant(TENANT_A) do
      kase = create_case
      task = Corvid::Task.record_chr_work!(taskable: kase, task_type: "home_visit", description: "Visit")
      assert_equal kase.tenant_identifier, task.reload.tenant_identifier
    end
  end

  test "record_chr_work! sets the task facility to the case facility" do
    with_tenant(TENANT_A) do
      kase = create_case
      assert_equal FACILITY_A, kase.facility_identifier
      task = Corvid::Task.record_chr_work!(taskable: kase, task_type: "home_visit", description: "Visit")
      assert_equal kase.facility_identifier, task.reload.facility_identifier
    end
  end

  # -- 4. Taskable outside the current tenant context ---------------------------

  test "record_chr_work! with a case from another tenant loaded unscoped raises ArgumentError and creates no row" do
    other_id = with_tenant(TENANT_B) { create_case(facility_identifier: FACILITY_OTHER).id }
    before = Corvid::Task.unscoped.count
    with_tenant(TENANT_A) do
      other_case = Corvid::Case.unscoped.find(other_id)
      assert_equal TENANT_B, other_case.tenant_identifier
      error = assert_raises(ArgumentError) do
        Corvid::Task.record_chr_work!(taskable: other_case, task_type: "home_visit", description: "Cross-tenant")
      end
      refute_kind_of Corvid::Task::InvalidTaskType, error
    end
    assert_equal before, Corvid::Task.unscoped.count
  end

  # -- 5. attrs is an allow-list (corvid#901 round 2) ----------------------------
  #
  # Only keys naming an ordinary Task column that is not a scoping or type
  # column are accepted. Every other key -- the attributes: bulk-assignment
  # route, multiparameter keys (anything containing "("), id, timestamps and
  # unknown names -- raises ArgumentError (not InvalidTaskType) and creates no
  # row in any tenant.

  [ :symbol, :string ].each do |form|
    test "record_chr_work! rejects #{form} key attributes carrying scope and type overrides and creates no row" do
      other_case = with_tenant(TENANT_B) { create_case(facility_identifier: FACILITY_OTHER) }
      with_tenant(TENANT_A) do
        kase = create_case
        forged_other_case = Corvid::Case.unscoped.find(other_case.id)
        attr_key = form == :symbol ? :attributes : "attributes"
        assert_rejected_override(kase, attr_key => {
          tenant_identifier: TENANT_B,
          taskable: forged_other_case,
          task_type: nil,
          facility_identifier: FACILITY_OTHER
        })
      end
      assert_empty Corvid::Task.unscoped.where(tenant_identifier: TENANT_B).to_a
    end
  end

  # Each entry: [multiparameter key, lambda(kase, other_case) => value].
  MULTIPARAMETER_OVERRIDES = [
    [ "task_type(1)", ->(_kase, _other) { "" } ],
    [ "facility_identifier(1)", ->(_kase, _other) { "" } ],
    [ "tenant_identifier(1)", ->(_kase, _other) { TENANT_B } ],
    [ "taskable_id(1)", ->(_kase, other) { other.id } ]
  ].freeze

  MULTIPARAMETER_OVERRIDES.each do |key, value_for|
    test "record_chr_work! rejects multiparameter key #{key} in attrs and creates no row" do
      other_case = with_tenant(TENANT_B) { create_case(facility_identifier: FACILITY_OTHER) }
      with_tenant(TENANT_A) do
        kase = create_case
        assert_rejected_override(kase, key => value_for.call(kase, other_case))
      end
    end
  end

  # Each entry: [key, lambda => value]. None of these is an ordinary,
  # caller-settable Task column.
  NON_ALLOWED_KEYS = [
    [ "id", -> { 987_654_321 } ],
    [ "created_at", -> { Time.utc(2001, 1, 1) } ],
    [ "patient_identifier", -> { "pt_chr_scoping_synthetic_2" } ]
  ].freeze

  NON_ALLOWED_KEYS.each do |key, value_for|
    [ :symbol, :string ].each do |form|
      test "record_chr_work! rejects #{form} key #{key} in attrs and creates no row" do
        with_tenant(TENANT_A) do
          kase = create_case
          attr_key = form == :symbol ? key.to_sym : key
          assert_rejected_override(kase, attr_key => value_for.call)
        end
      end
    end
  end

  test "record_chr_work! still accepts assignee_identifier, due_at and priority in attrs" do
    due_at = Time.utc(2027, 1, 15, 9, 30)
    with_tenant(TENANT_A) do
      kase = create_case
      task = Corvid::Task.record_chr_work!(
        taskable: kase,
        task_type: "home_visit",
        description: "Visit",
        assignee_identifier: "pr_chr_scoping_synthetic_1",
        due_at: due_at,
        priority: "urgent"
      )
      task.reload
      assert_equal "pr_chr_scoping_synthetic_1", task.assignee_identifier
      assert_equal due_at, task.due_at
      assert_equal "urgent", task.priority
      assert_equal "home_visit", task.task_type
      assert_equal TENANT_A, task.tenant_identifier
      assert_equal kase, task.taskable
    end
  end

  # -- 6. Forged taskable fails closed ------------------------------------------

  test "record_chr_work! with another tenant's case whose tenant is reassigned in memory raises ArgumentError and creates no row" do
    other_id = with_tenant(TENANT_B) { create_case(facility_identifier: FACILITY_OTHER).id }
    before = Corvid::Task.unscoped.count
    with_tenant(TENANT_A) do
      forged = Corvid::Case.unscoped.find(other_id)
      forged.tenant_identifier = TENANT_A
      assert forged.changed?
      error = assert_raises(ArgumentError) do
        Corvid::Task.record_chr_work!(taskable: forged, task_type: "home_visit", description: "Forged")
      end
      refute_kind_of Corvid::Task::InvalidTaskType, error
    end
    assert_equal before, Corvid::Task.unscoped.count
    assert_equal TENANT_B, Corvid::Case.unscoped.find(other_id).tenant_identifier
  end

  test "record_chr_work! with an unsaved case raises ArgumentError and creates no task or case row" do
    tasks_before = Corvid::Task.unscoped.count
    cases_before = Corvid::Case.unscoped.count
    with_tenant(TENANT_A) do
      unsaved = Corvid::Case.new(
        tenant_identifier: TENANT_A,
        patient_identifier: "pt_chr_scoping_synthetic_3",
        lifecycle_status: "intake",
        facility_identifier: FACILITY_A
      )
      assert unsaved.new_record?
      error = assert_raises(ArgumentError) do
        Corvid::Task.record_chr_work!(taskable: unsaved, task_type: "home_visit", description: "Unsaved")
      end
      refute_kind_of Corvid::Task::InvalidTaskType, error
    end
    assert_equal tasks_before, Corvid::Task.unscoped.count
    assert_equal cases_before, Corvid::Case.unscoped.count
  end

  private

  def assert_rejected_override(kase, override)
    before = Corvid::Task.unscoped.count
    error = assert_raises(ArgumentError) do
      Corvid::Task.record_chr_work!(
        taskable: kase,
        task_type: "home_visit",
        description: "Visit",
        **override
      )
    end
    refute_kind_of Corvid::Task::InvalidTaskType, error
    assert_equal before, Corvid::Task.unscoped.count
  end

  def create_case(patient_identifier: "pt_chr_scoping_synthetic_1", facility_identifier: FACILITY_A)
    create_case_record(patient_identifier: patient_identifier, lifecycle_status: "intake",
                       facility_identifier: facility_identifier)
  end
end
