# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"

# corvid#1140 (part of corvid#411): community referral history rows are
# written only by the referral, and a persisted row is read-only. Tests are
# taken from PR #1098 with their assertions unchanged. The read-only test
# drops PR #1098's transition! steps, which land with transition! in
# corvid#1142, and reads the opening row instead.
class Corvid::CommunityReferralTransitionAppendOnlyTest < ActiveSupport::TestCase
  include DbConstraintHelpers

  TENANT = "tnt_411"
  OTHER_TENANT = "tnt_411_other"
  FACILITY = "fac_411"
  STAFF = "staff_411_1"
  ORG = "org_411_a"
  T0 = Time.utc(2026, 3, 2, 15, 0, 0)

  # A refused write either returns false or raises.
  def assert_refused
    result = yield
    assert_equal false, result
  rescue ActiveRecord::ActiveRecordError => error
    assert error
  end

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

  # -- writer authority ------------------------------------------------------

  test "a direct transition create is refused even when the row would be consistent" do
    with_tenant(TENANT) do
      referral = initiate("forge")
      consistent = {
        tenant_identifier: TENANT,
        sequence: 2,
        from_status: "initiated",
        to_status: "accepted",
        actor_identifier: STAFF,
        occurred_at: T0 + 1.hour,
        reason_code: nil
      }

      assert_raises(ActiveRecord::RecordInvalid) do
        referral.transitions.create!(**consistent)
      end
      assert_raises(ActiveRecord::RecordInvalid) do
        referral.transitions.create!(**consistent, to_status: "delivered")
      end
      assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::CommunityReferralTransition.create!(**consistent, community_referral_id: referral.id)
      end

      row = referral.transitions.build(**consistent)
      assert_equal false, row.save(validate: false)
      assert_equal 1, history_count(referral)
      assert_equal "initiated", referral.reload.status
    end
  end

  # -- append-only ------------------------------------------------------------

  test "an existing transition row cannot be updated or destroyed" do
    with_tenant(TENANT) do
      referral = initiate
      row = referral.transitions.first
      snapshot = row.reload.attributes

      assert refused? { row.update(to_status: "accepted") }
      assert refused? { row.update!(actor_identifier: "staff_411_2") }
      row.actor_identifier = "staff_411_2"
      assert refused? { row.save }

      assert refused? { row.destroy }
      assert Corvid::CommunityReferralTransition.exists?(row.id)
      assert_equal snapshot, row.reload.attributes
    end
  end

  test "a transition row's attributes cannot be changed by update_attribute" do
    with_tenant(TENANT) do
      referral = initiate("tx_imm")
      row = referral.transitions.first
      assert_equal false, row.update_attribute(:tenant_identifier, OTHER_TENANT)
      assert_equal false, row.save(validate: false)
      assert_equal TENANT, Corvid::CommunityReferralTransition.unscoped.find(row.id).tenant_identifier
    end
  end

  test "a persisted transition is read-only and initiate! still appends" do
    with_tenant(TENANT) do
      assert_not Corvid::CommunityReferralTransition.new.readonly?

      referral = initiate("locked")
      assert_equal 1, history_count(referral)

      row = referral.transitions.order(:sequence).last
      assert row.readonly?
      assert_equal(
        Corvid::CommunityReferralTransition.column_names.sort,
        Corvid::CommunityReferralTransition.readonly_attributes.sort
      )
      original = row.reload.attributes

      assert_refused { row.increment!(:sequence, 5) }
      assert_refused { row.decrement!(:sequence) }
      assert_refused { Corvid::CommunityReferralTransition.update_counters(row.id, sequence: 10) }
      assert_refused { row.touch }
      assert_refused { row.update_column(:sequence, 9) }
      assert_refused { row.update_columns(sequence: 9) }
      assert_refused { row.save }
      assert_refused { row.update_attribute(:actor_identifier, "staff_411_2") }

      assert_equal original, row.reload.attributes

      second = initiate("locked_next")
      assert_equal 1, history_count(second)
      assert_equal 1, history_count(referral)
    end
  end

  test "a direct opening row is refused for a referral with no history" do
    with_tenant(TENANT) do
      Corvid::CommunityReferral.unscoped.insert_all!([
        {
          tenant_identifier: TENANT,
          referral_identifier: "rf_411_raw",
          patient_identifier: "pt_411_raw",
          receiving_organization_identifier: ORG,
          status: "initiated",
          facility_identifier: FACILITY,
          created_at: T0,
          updated_at: T0
        }
      ])
      raw = Corvid::CommunityReferral.unscoped.find_by!(tenant_identifier: TENANT, referral_identifier: "rf_411_raw")
      other = initiate("other")
      opening = {
        tenant_identifier: TENANT,
        community_referral_id: raw.id,
        sequence: 1,
        from_status: nil,
        to_status: "initiated",
        actor_identifier: STAFF,
        occurred_at: T0
      }

      assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::CommunityReferralTransition.create!(**opening)
      end
      assert_equal false, Corvid::CommunityReferralTransition.new(**opening).save(validate: false)

      refused = begin
        Corvid::CommunityReferralTransition.send(:with_referral_authority, other) do
          Corvid::CommunityReferralTransition.create!(**opening)
        end
        false
      rescue ActiveRecord::ActiveRecordError
        true
      end
      assert refused, "another referral's authority must not open this referral's history"
      assert_equal 0, history_count(raw)

      assert_raises(ActiveRecord::RecordInvalid) { initiate("blank_actor", actor_identifier: "  ") }
      assert Array(Thread.current[Corvid::CommunityReferralTransition::WRITER_KEY]).empty?
    end
  end
end
