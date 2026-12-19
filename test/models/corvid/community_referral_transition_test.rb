# frozen_string_literal: true

require "test_helper"

# corvid#411: append-only transition history rows for community referrals.
class Corvid::CommunityReferralTransitionTest < ActiveSupport::TestCase
  TENANT = "tnt_411"
  OTHER_TENANT = "tnt_411_other"
  FACILITY = "fac_411"
  STAFF = "staff_411_1"
  ORG = "org_411_a"
  T0 = Time.utc(2026, 3, 2, 15, 0, 0)

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  def initiate(suffix = "tr")
    with_tenant(TENANT) do
      Corvid::CommunityReferral.initiate!(
        referral_identifier: "rf_411_#{suffix}",
        patient_identifier: "pt_411_#{suffix}",
        receiving_organization_identifier: ORG,
        actor_identifier: STAFF,
        facility_identifier: FACILITY,
        occurred_at: T0
      )
    end
  end

  def raw_transition_row(referral, overrides = {})
    {
      tenant_identifier: TENANT,
      community_referral_id: referral.id,
      sequence: 99,
      from_status: "initiated",
      to_status: "accepted",
      actor_identifier: STAFF,
      reason_code: nil,
      occurred_at: T0 + 1.hour,
      created_at: T0,
      updated_at: T0
    }.merge(overrides)
  end

  # -- schema ----------------------------------------------------------------

  test "table is corvid_community_referral_transitions with the pinned columns" do
    assert_equal "corvid_community_referral_transitions", Corvid::CommunityReferralTransition.table_name
    expected = %w[
      id tenant_identifier community_referral_id sequence from_status to_status actor_identifier
      reason_code occurred_at created_at updated_at
    ]
    assert_equal expected.sort, Corvid::CommunityReferralTransition.column_names.sort
  end

  test "required columns are NOT NULL and from_status and reason_code are nullable" do
    cols = Corvid::CommunityReferralTransition.columns_hash
    %w[tenant_identifier community_referral_id sequence to_status actor_identifier occurred_at].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    %w[from_status reason_code].each do |c|
      assert_equal true, cols.fetch(c).null, "#{c} should be nullable"
    end
  end

  # -- association and ordering ---------------------------------------------

  test "referral transitions are ordered by sequence ascending" do
    with_tenant(TENANT) do
      referral = initiate
      referral.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      referral.transition!("scheduled", actor_identifier: STAFF, occurred_at: T0 + 2.hours)

      sequences = referral.transitions.pluck(:sequence)
      assert_equal [ 1, 2, 3 ], sequences
      assert_equal sequences.sort, sequences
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

  test "the database rejects a duplicate community_referral_id and sequence pair" do
    with_tenant(TENANT) do
      referral = initiate
      assert_db_rejects do
        Corvid::CommunityReferralTransition.insert_all!([ raw_transition_row(referral, sequence: 1) ])
      end
      assert_equal 1, Corvid::CommunityReferralTransition.where(community_referral_id: referral.id).count
    end
  end

  test "the database rejects an unknown to_status" do
    with_tenant(TENANT) do
      referral = initiate
      assert_db_rejects do
        Corvid::CommunityReferralTransition.insert_all!([ raw_transition_row(referral, to_status: "shipped") ])
      end
    end
  end

  test "the database rejects a blank actor_identifier" do
    with_tenant(TENANT) do
      referral = initiate
      assert_db_rejects do
        Corvid::CommunityReferralTransition.insert_all!([ raw_transition_row(referral, actor_identifier: "   ") ])
      end
    end
  end

  test "the database rejects sequence less than one" do
    with_tenant(TENANT) do
      referral = initiate
      assert_db_rejects do
        Corvid::CommunityReferralTransition.insert_all!([ raw_transition_row(referral, sequence: 0) ])
      end
    end
  end

  test "the database rejects a reason_code outside the decline and unreachable lists" do
    with_tenant(TENANT) do
      referral = initiate
      assert_db_rejects do
        Corvid::CommunityReferralTransition.insert_all!([ raw_transition_row(referral, reason_code: "ghosted") ])
      end
      assert_db_rejects do
        Corvid::CommunityReferralTransition.insert_all!([
          raw_transition_row(referral, to_status: "accepted", reason_code: "other")
        ])
      end
      assert_db_rejects do
        Corvid::CommunityReferralTransition.insert_all!([
          raw_transition_row(referral, to_status: "declined", reason_code: nil)
        ])
      end
      assert_db_rejects do
        Corvid::CommunityReferralTransition.insert_all!([
          raw_transition_row(referral, to_status: "declined", reason_code: "client_relocated")
        ])
      end
      Corvid::CommunityReferralTransition.insert_all!([
        raw_transition_row(referral, to_status: "declined", reason_code: "other")
      ])
      assert_equal 2, Corvid::CommunityReferralTransition.where(community_referral_id: referral.id).count
    end
  end

  test "the database accepts a valid raw insert row" do
    with_tenant(TENANT) do
      referral = initiate
      Corvid::CommunityReferralTransition.insert_all!([ raw_transition_row(referral) ])
      assert_equal 2, Corvid::CommunityReferralTransition.where(community_referral_id: referral.id).count
    end
  end

  # -- same-tenant referral -------------------------------------------------

  test "a transition whose referral is in another tenant is invalid" do
    other_referral = nil
    with_tenant(OTHER_TENANT) do
      other_referral = Corvid::CommunityReferral.initiate!(
        referral_identifier: "rf_411_xt",
        patient_identifier: "pt_411_xt",
        receiving_organization_identifier: ORG,
        actor_identifier: STAFF,
        occurred_at: T0
      )
    end

    with_tenant(TENANT) do
      referral = initiate("local")
      row = Corvid::CommunityReferralTransition.new(
        community_referral: other_referral,
        sequence: 2,
        from_status: "initiated",
        to_status: "accepted",
        actor_identifier: STAFF,
        occurred_at: T0 + 1.hour
      )
      row.community_referral_id = other_referral.id
      refute row.save
      assert row.errors[:community_referral].any? || row.errors[:base].any?
      assert_equal 1, referral.transitions.count
    end
  end
end
