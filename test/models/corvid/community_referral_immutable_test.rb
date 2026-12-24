# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"

# corvid#1140 (part of corvid#411): once created, a community referral keeps
# its tenant, referral, patient and receiving organization identifiers and
# its created_at. facility_identifier may change. status does not change
# outside the referral's own writer, and destroy is refused. Tests are taken
# from PR #1098 with their assertions unchanged.
class Corvid::CommunityReferralImmutableTest < ActiveSupport::TestCase
  include DbConstraintHelpers

  TENANT = "tnt_411"
  OTHER_TENANT = "tnt_411_other"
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

  # -- immutable identifiers ------------------------------------------------

  test "tenant patient referral and receiving organization cannot change and facility can" do
    with_tenant(TENANT) do
      referral = initiate("imm")
      error = assert_raises(ActiveRecord::RecordInvalid) do
        referral.update!(tenant_identifier: OTHER_TENANT)
      end
      assert error.record.errors[:tenant_identifier].any?

      assert_equal false, referral.update_attribute(:patient_identifier, "pt_411_moved")
      referral.referral_identifier = "rf_411_moved"
      assert_equal false, referral.save(validate: false)
      assert_raises(ActiveRecord::RecordNotSaved) do
        referral.update_attribute!(:receiving_organization_identifier, "org_411_moved")
      end

      stored = Corvid::CommunityReferral.unscoped.find(referral.id)
      assert_equal TENANT, stored.tenant_identifier
      assert_equal "pt_411_imm", stored.patient_identifier
      assert_equal "rf_411_imm", stored.referral_identifier
      assert_equal ORG, stored.receiving_organization_identifier

      assert_equal true, referral.reload.update!(facility_identifier: "fac_411_b")
      assert_equal "fac_411_b", referral.reload.facility_identifier
      assert_equal true, referral.update!(patient_identifier: referral.patient_identifier)
    end
  end

  test "created_at cannot change" do
    with_tenant(TENANT) do
      referral = initiate("stamp")
      original = referral.created_at
      error = assert_raises(ActiveRecord::RecordInvalid) do
        referral.update!(created_at: original + 2.days)
      end
      assert error.record.errors[:created_at].any?
      assert_equal original, Corvid::CommunityReferral.unscoped.find(referral.id).created_at
      assert_equal(
        Corvid::CommunityReferral::IMMUTABLE_IDENTIFIERS.sort,
        Corvid::CommunityReferral.readonly_attributes.sort
      )
    end
  end

  # -- status cannot change outside the referral's writer --------------------

  test "status changes that skip validations are refused and save still reports status" do
    with_tenant(TENANT) do
      referral = initiate("status")
      referral.status = "accepted"
      assert_equal false, referral.save
      assert referral.errors[:status].any?

      assert_equal false, referral.update_attribute(:status, "accepted")
      assert_raises(ActiveRecord::RecordNotSaved) do
        referral.update_attribute!(:status, "scheduled")
      end
      referral.status = "delivered"
      assert_equal false, referral.save(validate: false)
      assert_equal "initiated", Corvid::CommunityReferral.unscoped.find(referral.id).status
    end
  end

  test "status cannot change through assignment or update on an existing referral" do
    with_tenant(TENANT) do
      referral = initiate
      referral.status = "accepted"
      refute referral.save
      assert referral.errors[:status].any?

      assert_raises(ActiveRecord::RecordInvalid) do
        referral.update!(status: "scheduled")
      end
      assert_equal "initiated", referral.reload.status
    end
  end

  test "a referral cannot be destroyed" do
    with_tenant(TENANT) do
      referral = initiate
      assert refused? { referral.destroy }
      assert Corvid::CommunityReferral.exists?(referral.id)
    end
  end
end
