# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# corvid#901 fix round: the CHR task type resolver agrees with the attribute.
# All identifiers are synthetic.
class Corvid::TaskChrTypeResolutionTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT = "tnt_chr_resolution_test"

  test "record_chr_work! accepts a valid Symbol type and stores its string form" do
    with_tenant(TENANT) do
      task = Corvid::Task.record_chr_work!(taskable: create_case, task_type: :home_visit, description: "Visit")
      assert_equal "home_visit", task.reload.task_type
    end
  end

  test "of_task_type accepts a valid Symbol type" do
    with_tenant(TENANT) do
      task = Corvid::Task.record_chr_work!(taskable: create_case, task_type: "transport", description: "Ride")
      assert_includes Corvid::Task.of_task_type(:transport, tenant_identifier: TENANT), task
    end
  end

  test "a non-breaking space is could-not-determine from record_chr_work!" do
    with_tenant(TENANT) do
      error = assert_raises(Corvid::Task::InvalidTaskType) do
        Corvid::Task.record_chr_work!(taskable: create_case, task_type: "\u00A0", description: "Visit")
      end
      assert_equal :could_not_determine, error.reason
    end
  end

  test "a non-breaking space type fails validation as blank" do
    with_tenant(TENANT) do
      task = Corvid::Task.new(taskable: create_case, description: "Visit", task_type: "\u00A0")
      assert_not task.valid?
      assert task.errors.of_kind?(:task_type, :blank)
    end
  end

  test "InvalidTaskType rejects an unknown reason" do
    assert_raises(ArgumentError) { Corvid::Task::InvalidTaskType.new(:typo) }
    assert_equal :determined_no, Corvid::Task::InvalidTaskType.new(:determined_no).reason
  end

  private

  def create_case
    create_case_record(patient_identifier: "pt_chr_resolution_1", lifecycle_status: "intake", facility_identifier: "fac_chr_resolution")
  end
end
