# frozen_string_literal: true

require "test_helper"

class Corvid::PrcReferralAutoPopulateTenantTest < ActiveSupport::TestCase
  TENANT_A = "tnt_prc_auto_pop_a"
  TENANT_B = "tnt_prc_auto_pop_b"

  test "begin_eligibility_review with no ambient tenant creates checklist and exception task under referral tenant" do
    referral = build_submitted_referral(emergency: true, notification_date: nil)

    Corvid::TenantContext.reset!
    assert_nil Corvid::TenantContext.current_tenant_identifier

    Corvid::PrcReferral.unscoped.find(referral.id).begin_eligibility_review!

    assert_nil Corvid::TenantContext.current_tenant_identifier

    with_tenant(TENANT_A) do
      ref = Corvid::PrcReferral.find(referral.id)
      assert ref.eligibility_checklist.present?, "expected eligibility checklist under #{TENANT_A}"
      exception_tasks = ref.tasks.select { |t| t.description.start_with?("Exception review required") }
      assert_equal 1, exception_tasks.size
      assert_equal TENANT_A, exception_tasks.first.tenant_identifier
    end

    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  test "begin_eligibility_review with ambient tenant matching referral creates checklist and exception task" do
    referral = build_submitted_referral(emergency: true, notification_date: nil)

    Corvid::TenantContext.reset!
    with_tenant(TENANT_A) do
      ref = Corvid::PrcReferral.find(referral.id)
      ref.begin_eligibility_review!

      reloaded = Corvid::PrcReferral.find(referral.id)
      assert reloaded.eligibility_checklist.present?
      exception_tasks = reloaded.tasks.select { |t| t.description.start_with?("Exception review required") }
      assert_equal 1, exception_tasks.size
      assert_equal TENANT_A, exception_tasks.first.tenant_identifier
    end
  end

  test "begin_eligibility_review with conflicting ambient tenant leaves no checklist or exception task" do
    referral = build_submitted_referral(emergency: true, notification_date: nil)

    Corvid::TenantContext.reset!
    with_tenant(TENANT_B) do
      ref = Corvid::PrcReferral.unscoped.find(referral.id)
      ref.begin_eligibility_review!
    end

    assert_equal 0, Corvid::EligibilityChecklist.unscoped.where(prc_referral_id: referral.id).count
    assert_equal 0, exception_review_tasks_unscoped(referral.id).count
  end

  test "begin_eligibility_review for non-exception referral with no ambient tenant populates checklist only" do
    referral = build_submitted_referral(emergency: false, notification_date: nil)

    Corvid::TenantContext.reset!
    Corvid::PrcReferral.unscoped.find(referral.id).begin_eligibility_review!

    with_tenant(TENANT_A) do
      ref = Corvid::PrcReferral.find(referral.id)
      assert ref.eligibility_checklist.present?
      assert_equal 0, ref.tasks.count
    end

    assert_equal 0, exception_review_tasks_unscoped(referral.id).count
  end

  private

  def build_submitted_referral(emergency:, notification_date:)
    referral = nil
    with_tenant(TENANT_A) do
      kase = Corvid::Case.create!(patient_identifier: "pt_auto_pop_#{SecureRandom.hex(3)}")
      referral = Corvid::PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_#{SecureRandom.hex(4)}",
        emergency_flag: emergency,
        notification_date: notification_date
      )
      referral.submit!
      referral.reload
    end
    referral
  end

  def exception_review_tasks_unscoped(referral_id)
    Corvid::Task.unscoped.where(
      taskable_type: "Corvid::PrcReferral",
      taskable_id: referral_id
    ).where("description LIKE ?", "Exception review required%")
  end
end
