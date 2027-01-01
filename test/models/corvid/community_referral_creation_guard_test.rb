# frozen_string_literal: true

require "test_helper"

# corvid#1140 (part of corvid#411): a community referral is created only
# through initiate!. Plain create, dup and clone, a record left by a failed
# initiate!, and a referral whose history insert fails inside an outer
# transaction cannot persist. Tests are taken from PR #1098 with their
# assertions unchanged.
class Corvid::CommunityReferralCreationGuardTest < ActiveSupport::TestCase
  TENANT = "tnt_411"
  FACILITY = "fac_411"
  STAFF = "staff_411_1"
  ORG = "org_411_a"
  T0 = Time.utc(2026, 3, 2, 15, 0, 0)

  def initiate(suffix = "int", **extra)
    Corvid::CommunityReferral.initiate!(
      {
        referral_identifier: "rf_411_#{suffix}",
        patient_identifier: "pt_411_#{suffix}",
        receiving_organization_identifier: ORG,
        actor_identifier: STAFF,
        facility_identifier: FACILITY,
        occurred_at: T0
      }.merge(extra)
    )
  end

  def history_count(referral)
    Corvid::CommunityReferralTransition.unscoped.where(
      tenant_identifier: referral.tenant_identifier,
      community_referral_id: referral.id
    ).count
  end

  # clone shares the attribute hash. Copy it, clear the id, and mark the
  # copy new so save attempts an insert.
  def clone_as_new_row(referral)
    cloned = referral.clone
    cloned.instance_variable_set(
      :@attributes,
      cloned.instance_variable_get(:@attributes).deep_dup
    )
    cloned.id = nil
    cloned.instance_variable_set(:@new_record, true)
    cloned
  end

  # -- creation only through initiate! --------------------------------------

  test "plain create is refused and writes no row" do
    with_tenant(TENANT) do
      record = Corvid::CommunityReferral.new(
        referral_identifier: "rf_411_direct",
        patient_identifier: "pt_411_direct",
        receiving_organization_identifier: ORG,
        status: "initiated"
      )
      assert_equal false, record.save
      assert record.errors[:base].any?
      assert_not Corvid::CommunityReferral.unscoped.exists?(referral_identifier: "rf_411_direct")

      error = assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::CommunityReferral.create!(
          referral_identifier: "rf_411_direct_bang",
          patient_identifier: "pt_411_direct_bang",
          receiving_organization_identifier: ORG,
          status: "initiated"
        )
      end
      assert error.record.errors[:base].any?

      bypass = Corvid::CommunityReferral.new(
        tenant_identifier: TENANT,
        referral_identifier: "rf_411_direct_raw",
        patient_identifier: "pt_411_direct_raw",
        receiving_organization_identifier: ORG,
        status: "initiated"
      )
      assert_equal false, bypass.save(validate: false)
      assert_not Corvid::CommunityReferral.unscoped.exists?(referral_identifier: "rf_411_direct_raw")
    end
  end

  test "dup and clone cannot persist another initiated referral" do
    with_tenant(TENANT) do
      referral = initiate("permit")

      duplicate = referral.dup
      duplicate.referral_identifier = "rf_411_dup_copy"
      duplicate.patient_identifier = "pt_411_dup_copy"
      assert_equal false, duplicate.save
      assert duplicate.errors[:base].any?
      assert_not Corvid::CommunityReferral.unscoped.exists?(referral_identifier: "rf_411_dup_copy")

      bypassed = referral.dup
      bypassed.referral_identifier = "rf_411_dup_bypass"
      bypassed.patient_identifier = "pt_411_dup_bypass"
      assert_equal false, bypassed.save(validate: false)
      assert_not Corvid::CommunityReferral.unscoped.exists?(referral_identifier: "rf_411_dup_bypass")

      cloned = clone_as_new_row(referral)
      cloned.referral_identifier = "rf_411_clone_copy"
      cloned.patient_identifier = "pt_411_clone_copy"
      assert_equal false, cloned.save
      assert cloned.errors[:base].any?
      assert_not Corvid::CommunityReferral.unscoped.exists?(referral_identifier: "rf_411_clone_copy")

      cloned_bypass = clone_as_new_row(referral)
      cloned_bypass.referral_identifier = "rf_411_clone_bypass"
      cloned_bypass.patient_identifier = "pt_411_clone_bypass"
      assert_equal false, cloned_bypass.save(validate: false)
      assert_not Corvid::CommunityReferral.unscoped.exists?(referral_identifier: "rf_411_clone_bypass")

      stored = Corvid::CommunityReferral.unscoped.find(referral.id)
      assert_equal referral.id, stored.id
      assert_equal "rf_411_permit", stored.referral_identifier
      assert_equal "initiated", stored.status
      assert_equal 1, history_count(referral)
    end
  end

  test "a failed initiate! does not leave a record that can be saved" do
    with_tenant(TENANT) do
      error = assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::CommunityReferral.initiate!(
          referral_identifier: "rf_411_retry",
          patient_identifier: "",
          receiving_organization_identifier: ORG,
          actor_identifier: STAFF,
          occurred_at: T0
        )
      end
      record = error.record
      record.patient_identifier = "pt_411_retry"
      assert_equal false, record.save
      assert_equal false, record.save(validate: false)
      assert_not Corvid::CommunityReferral.unscoped.exists?(referral_identifier: "rf_411_retry")
    end
  end

  test "creating a referral with a status other than initiated is refused" do
    with_tenant(TENANT) do
      record = Corvid::CommunityReferral.new(
        referral_identifier: "rf_411_new",
        patient_identifier: "pt_411_new",
        receiving_organization_identifier: ORG,
        status: "accepted"
      )
      refute record.save
      assert record.errors[:status].any?
      refute Corvid::CommunityReferral.exists?(referral_identifier: "rf_411_new")
    end
  end

  # -- savepoints -------------------------------------------------------------

  test "initiate! rolls back the referral when history fails inside an outer transaction" do
    with_tenant(TENANT) do
      ActiveRecord::Base.transaction do
        assert_raises(ActiveRecord::RecordInvalid) do
          Corvid::CommunityReferral.initiate!(
            referral_identifier: "rf_411_savepoint",
            patient_identifier: "pt_411_savepoint",
            receiving_organization_identifier: ORG,
            actor_identifier: "  ",
            facility_identifier: FACILITY,
            occurred_at: T0
          )
        end
        assert_nil Corvid::CommunityReferral.find_by(referral_identifier: "rf_411_savepoint")
      end
    end
  end
end
