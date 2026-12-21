# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# corvid#901 (slice 1 of #105): CHR work recorded as typed Tasks.
#
# A Community Health Representative records home visits, transport, outreach
# and health education as a Corvid::Task on a Corvid::Case. An untyped Task
# (task_type nil) keeps working exactly as before. A type that is given must be
# one of ours; anything else fails closed and says whether the system could not
# determine the type (blank) or determined it is not a CHR type (unknown).
#
# All identifiers below are synthetic.
class Corvid::TaskChrTypeTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT = "tnt_chr_task_test"
  OTHER_TENANT = "tnt_other"
  CHR_TYPES = %w[home_visit transport outreach education].freeze

  # -- CHR_TASK_TYPES ---------------------------------------------------------

  test "CHR_TASK_TYPES is exactly the four CHR types, frozen" do
    assert_equal CHR_TYPES, Corvid::Task::CHR_TASK_TYPES
    assert Corvid::Task::CHR_TASK_TYPES.frozen?
  end

  # -- task_type attribute: untyped stays as today -----------------------------

  test "a task created without a type is valid and stays untyped" do
    with_tenant(TENANT) do
      task = create_task(description: "Untyped follow-up")
      assert task.persisted?
      assert_nil task.task_type
      assert_nil task.reload.task_type
    end
  end

  # -- task_type attribute: the four types ---------------------------------------

  CHR_TYPES.each do |type|
    test "task_type #{type} is valid and persists as given" do
      with_tenant(TENANT) do
        task = create_task(description: "CHR #{type}", task_type: type)
        assert task.persisted?
        assert_equal type, task.reload.task_type
      end
    end
  end

  # -- task_type attribute: unknown values (determined-no) -----------------------

  [ "social_call", "HOME_VISIT", "home visit" ].each do |value|
    test "task_type #{value.inspect} is invalid as determined-no and is not coerced" do
      with_tenant(TENANT) do
        task = Corvid::Task.new(taskable: create_case, description: "Unknown type", task_type: value)
        refute task.valid?
        assert_includes task.errors.details[:task_type], { error: :inclusion, value: value }
        assert_equal value, task.task_type
        assert_equal 0, Corvid::Task.unscoped.where(task_type: value).count
      end
    end
  end

  # -- task_type attribute: blank values (could-not-determine) -------------------

  [ "", "   " ].each do |value|
    test "task_type #{value.inspect} is invalid as could-not-determine and is not turned into nil" do
      with_tenant(TENANT) do
        task = Corvid::Task.new(taskable: create_case, description: "Blank type", task_type: value)
        refute task.valid?
        assert_includes task.errors.details[:task_type], { error: :blank }
        refute_nil task.task_type, "a blank task_type must not be coerced to nil (untyped)"
      end
    end
  end

  test "changing a typed task to an unknown type is invalid on update" do
    with_tenant(TENANT) do
      task = create_task(description: "CHR visit", task_type: "home_visit")
      refute task.update(task_type: "social_call")
      assert_includes task.errors.details[:task_type], { error: :inclusion, value: "social_call" }
      assert_equal "home_visit", task.reload.task_type
    end
  end

  # -- Database backstop -------------------------------------------------------

  test "the database rejects an unknown task_type even when validation is skipped" do
    assert_includes Corvid::Task.column_names, "task_type"
    with_tenant(TENANT) do
      task = create_task(description: "CHR transport", task_type: "transport")
      assert_raises(ActiveRecord::StatementInvalid) do
        Corvid::Task.transaction(requires_new: true) { task.update_column(:task_type, "social_call") }
      end
      assert_equal "transport", Corvid::Task.find(task.id).task_type
    end
  end

  test "the database rejects a blank task_type even when validation is skipped" do
    assert_includes Corvid::Task.column_names, "task_type"
    with_tenant(TENANT) do
      task = create_task(description: "CHR outreach", task_type: "outreach")
      assert_raises(ActiveRecord::StatementInvalid) do
        Corvid::Task.transaction(requires_new: true) { task.update_column(:task_type, "") }
      end
      assert_equal "outreach", Corvid::Task.find(task.id).task_type
    end
  end

  test "the database allows a nil task_type" do
    assert_includes Corvid::Task.column_names, "task_type"
    with_tenant(TENANT) do
      task = create_task(description: "CHR education", task_type: "education")
      task.update_column(:task_type, nil)
      assert_nil Corvid::Task.find(task.id).task_type
    end
  end

  # -- chr_work? ---------------------------------------------------------------

  CHR_TYPES.each do |type|
    test "chr_work? is true for #{type}" do
      with_tenant(TENANT) do
        assert create_task(description: "CHR #{type}", task_type: type).chr_work?
      end
    end
  end

  test "chr_work? is false for an untyped task" do
    with_tenant(TENANT) do
      refute create_task(description: "Untyped").chr_work?
    end
  end

  # -- record_chr_work! --------------------------------------------------------

  test "record_chr_work! creates a persisted task of the given type with extra attributes" do
    with_tenant(TENANT) do
      kase = create_case
      due = 3.days.from_now.change(usec: 0)
      task = Corvid::Task.record_chr_work!(
        taskable: kase,
        task_type: "home_visit",
        description: "Home visit for synthetic patient",
        assignee_identifier: "prac_chr_synthetic_1",
        due_at: due
      )
      assert_kind_of Corvid::Task, task
      assert task.persisted?
      task.reload
      assert_equal "home_visit", task.task_type
      assert_equal kase, task.taskable
      assert_equal "Home visit for synthetic patient", task.description
      assert_equal "prac_chr_synthetic_1", task.assignee_identifier
      assert_equal due, task.due_at
      assert_equal TENANT, task.tenant_identifier
    end
  end

  test "InvalidTaskType is an ArgumentError" do
    assert Corvid::Task::InvalidTaskType < ArgumentError
  end

  [ nil, "" ].each do |value|
    test "record_chr_work! with task_type #{value.inspect} raises could_not_determine and creates no row" do
      with_tenant(TENANT) do
        kase = create_case
        error = assert_raises(Corvid::Task::InvalidTaskType) do
          Corvid::Task.record_chr_work!(taskable: kase, task_type: value, description: "No type given")
        end
        assert_equal :could_not_determine, error.reason
        assert_equal 0, Corvid::Task.unscoped.count
      end
    end
  end

  test "record_chr_work! with an unknown task_type raises determined_no and creates no row" do
    with_tenant(TENANT) do
      kase = create_case
      error = assert_raises(Corvid::Task::InvalidTaskType) do
        Corvid::Task.record_chr_work!(taskable: kase, task_type: "social_call", description: "Unknown type")
      end
      assert_equal :determined_no, error.reason
      assert_equal 0, Corvid::Task.unscoped.count
    end
  end

  test "record_chr_work! rejects a Case from another tenant and creates no row" do
    other_case = with_tenant(OTHER_TENANT) { create_case }
    assert_equal OTHER_TENANT, other_case.tenant_identifier

    with_tenant(TENANT) do
      error = assert_raises(ArgumentError) do
        Corvid::Task.record_chr_work!(taskable: other_case, task_type: "transport", description: "Cross-tenant")
      end
      refute_kind_of Corvid::Task::InvalidTaskType, error
    end
    assert_equal 0, Corvid::Task.unscoped.count
  end

  # -- of_task_type (explicit tenant read) -------------------------------------

  test "of_task_type returns only that type for the given tenant" do
    visit = nil
    with_tenant(TENANT) do
      kase = create_case
      visit = create_task(description: "Visit", task_type: "home_visit", taskable: kase)
      create_task(description: "Ride", task_type: "transport", taskable: kase)
      create_task(description: "Untyped", taskable: kase)
    end
    with_tenant(OTHER_TENANT) do
      create_task(description: "Other tenant visit", task_type: "home_visit")
    end

    with_tenant(TENANT) do
      result = Corvid::Task.of_task_type("home_visit", tenant_identifier: TENANT).to_a
      assert_equal [ visit.id ], result.map(&:id)
    end
  end

  test "of_task_type rejects a tenant other than the context tenant" do
    with_tenant("tnt_b") do
      create_task(description: "B visit", task_type: "home_visit")
    end
    with_tenant(TENANT) do
      create_task(description: "A visit", task_type: "home_visit")
      error = assert_raises(ArgumentError) do
        Corvid::Task.of_task_type("home_visit", tenant_identifier: "tnt_b")
      end
      refute_kind_of Corvid::Task::InvalidTaskType, error
    end
  end

  [ nil, "", "   " ].each do |tenant|
    test "of_task_type with tenant_identifier #{tenant.inspect} raises ArgumentError" do
      with_tenant(TENANT) do
        create_task(description: "Visit", task_type: "home_visit")
        error = assert_raises(ArgumentError) do
          Corvid::Task.of_task_type("home_visit", tenant_identifier: tenant)
        end
        refute_kind_of Corvid::Task::InvalidTaskType, error
      end
    end
  end

  test "of_task_type with an unknown type raises determined_no" do
    with_tenant(TENANT) do
      create_task(description: "Visit", task_type: "home_visit")
      error = assert_raises(Corvid::Task::InvalidTaskType) do
        Corvid::Task.of_task_type("social_call", tenant_identifier: TENANT)
      end
      assert_equal :determined_no, error.reason
    end
  end

  [ nil, "", "   " ].each do |value|
    test "of_task_type with type #{value.inspect} raises could_not_determine and never returns all tasks" do
      with_tenant(TENANT) do
        create_task(description: "Visit", task_type: "home_visit")
        create_task(description: "Untyped")
        error = assert_raises(Corvid::Task::InvalidTaskType) do
          Corvid::Task.of_task_type(value, tenant_identifier: TENANT)
        end
        assert_equal :could_not_determine, error.reason
      end
    end
  end

  private

  def create_case(patient_identifier: "pt_chr_synthetic_1")
    create_case_record(patient_identifier: patient_identifier, lifecycle_status: "intake",
                       facility_identifier: "fac_chr_synthetic")
  end

  def create_task(description: "CHR test task", **attrs)
    Corvid::Task.create!(
      taskable: attrs.delete(:taskable) || create_case,
      description: description,
      **attrs
    )
  end
end
