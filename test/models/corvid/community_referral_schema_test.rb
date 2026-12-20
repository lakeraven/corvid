# frozen_string_literal: true

require "test_helper"

# corvid#1139 (part of corvid#411): the community referral tables and the
# database constraints that refuse rows breaking the lifecycle rules. The
# models are read-only in this slice, so every row here is a raw insert.
# Tests are taken from PR #1098 with their assertions unchanged.
class Corvid::CommunityReferralSchemaTest < ActiveSupport::TestCase
  TENANT = "tnt_411"
  OTHER_TENANT = "tnt_411_other"
  FACILITY = "fac_411"
  STAFF = "staff_411_1"
  ORG = "org_411_a"
  T0 = Time.utc(2026, 3, 2, 15, 0, 0)

  EXPECTED_TRANSITIONS = {
    "initiated" => %w[accepted declined unable_to_reach],
    "accepted" => %w[scheduled declined unable_to_reach],
    "scheduled" => %w[delivered declined unable_to_reach],
    "delivered" => %w[outcome_recorded],
    "outcome_recorded" => [],
    "declined" => [],
    "unable_to_reach" => []
  }.freeze

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  # A refused write either returns false or raises.
  def assert_refused
    result = yield
    assert_equal false, result
  rescue ActiveRecord::ActiveRecordError => error
    assert error
  end

  # A referral and its sequence-1 history row, written by raw insert because
  # the models cannot write in this slice. initiate! replaces this in
  # corvid#1140.
  def initiate(suffix = "a")
    Corvid::CommunityReferral.unscoped.insert_all!([
      raw_referral_row(referral_identifier: "rf_411_#{suffix}", patient_identifier: "pt_411_#{suffix}")
    ])
    referral = Corvid::CommunityReferral.unscoped.find_by!(tenant_identifier: TENANT, referral_identifier: "rf_411_#{suffix}")
    Corvid::CommunityReferralTransition.unscoped.insert_all!([
      raw_transition_row(referral, sequence: 1, from_status: nil, to_status: "initiated", occurred_at: T0)
    ])
    referral
  end

  def raw_referral_row(overrides = {})
    {
      tenant_identifier: TENANT,
      referral_identifier: "rf_411_ins",
      patient_identifier: "pt_411_ins",
      receiving_organization_identifier: ORG,
      status: "initiated",
      facility_identifier: FACILITY,
      created_at: T0,
      updated_at: T0
    }.merge(overrides)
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

  def history_count(referral)
    Corvid::CommunityReferralTransition.unscoped.where(
      tenant_identifier: referral.tenant_identifier,
      community_referral_id: referral.id
    ).count
  end

  # -- constants and referral schema ------------------------------------------

  test "status and reason code lists are pinned" do
    assert_equal(
      %w[initiated accepted scheduled delivered outcome_recorded declined unable_to_reach],
      Corvid::CommunityReferral::STATUSES
    )
    assert_equal %w[outcome_recorded declined unable_to_reach], Corvid::CommunityReferral::TERMINAL_STATUSES
    assert_equal EXPECTED_TRANSITIONS, Corvid::CommunityReferral::ALLOWED_TRANSITIONS
    assert_equal %w[client_declined capacity_full service_not_offered out_of_service_area other],
                 Corvid::CommunityReferral::DECLINE_REASONS
    assert_equal %w[no_contact_after_attempts invalid_contact_information client_relocated other],
                 Corvid::CommunityReferral::UNREACHABLE_REASONS
    assert Corvid::CommunityReferral::STATUSES.frozen?
    assert Corvid::CommunityReferral::ALLOWED_TRANSITIONS.frozen?
  end

  test "table is corvid_community_referrals with the pinned columns" do
    assert_equal "corvid_community_referrals", Corvid::CommunityReferral.table_name
    expected = %w[
      id tenant_identifier facility_identifier referral_identifier patient_identifier
      receiving_organization_identifier status created_at updated_at
    ]
    assert_equal expected.sort, Corvid::CommunityReferral.column_names.sort
  end

  test "there is no free-text column" do
    names = Corvid::CommunityReferral.column_names
    %w[notes note reason rationale name comment description detail text].each do |word|
      assert names.none? { |n| n.include?(word) }, "column containing #{word.inspect} in #{names.inspect}"
    end
  end

  test "required columns are NOT NULL and facility_identifier is nullable" do
    cols = Corvid::CommunityReferral.columns_hash
    %w[tenant_identifier referral_identifier patient_identifier receiving_organization_identifier status].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    assert_equal true, cols.fetch("facility_identifier").null
  end

  # -- initiate! ------------------------------------------------------------

  # -- referral raw inserts ---------------------------------------------------

  test "the database rejects whitespace-only identifiers on raw insert" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::CommunityReferral.insert_all!([ raw_referral_row(referral_identifier: "   ") ])
      end
      assert_db_rejects do
        Corvid::CommunityReferral.insert_all!([ raw_referral_row(patient_identifier: "  ") ])
      end
      assert_db_rejects do
        Corvid::CommunityReferral.insert_all!([ raw_referral_row(receiving_organization_identifier: "  ") ])
      end
      assert_equal 0, Corvid::CommunityReferral.unscoped.count
    end
  end

  test "the database rejects an unknown status on raw insert" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::CommunityReferral.insert_all!([ raw_referral_row(status: "shipped") ]) }
      assert_equal 0, Corvid::CommunityReferral.unscoped.count
    end
  end


  # -- transition schema -----------------------------------------------------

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
  # -- transition raw inserts ------------------------------------------------

  test "the database rejects a duplicate community_referral_id and sequence pair" do
    with_tenant(TENANT) do
      referral = initiate
      # A valid opening row (sequence 1, nil from_status, to_status "initiated"),
      # so the sequence/from_status check passes and only the unique
      # (community_referral_id, sequence) index can reject it.
      duplicate_opening_row = raw_transition_row(
        referral, sequence: 1, from_status: nil, to_status: "initiated", reason_code: nil
      )
      assert_db_rejects do
        Corvid::CommunityReferralTransition.insert_all!([ duplicate_opening_row ])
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

  test "the database rejects a from_status that is not null exactly on sequence 1" do
    with_tenant(TENANT) do
      # Each row below is otherwise valid: it is an allowed edge, carries the
      # reason code its destination requires, and does not collide with the
      # unique (community_referral_id, sequence) index. Only the
      # sequence/from_status check can reject it.
      chained = initiate("seq_from_chain")
      assert_db_rejects do
        # A second opening row partway through a chain: sequence 2 with a nil from_status.
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            chained,
            sequence: 2,
            from_status: nil,
            to_status: "initiated",
            reason_code: nil
          )
        ])
      end

      Corvid::CommunityReferral.unscoped.insert_all!([
        raw_referral_row(
          referral_identifier: "rf_411_seq_from_bare",
          patient_identifier: "pt_411_seq_from_bare"
        )
      ])
      bare = Corvid::CommunityReferral.unscoped.find_by!(referral_identifier: "rf_411_seq_from_bare")
      assert_db_rejects do
        # A non-opening edge at sequence 1; the referral has no history yet, so
        # the unique index cannot reject it either.
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            bare,
            sequence: 1,
            from_status: "initiated",
            to_status: "accepted",
            reason_code: nil
          )
        ])
      end

      assert_equal 1, history_count(chained)
      assert_equal 0, history_count(bare)
    end
  end

  test "the database rejects a whitespace-only tenant_identifier on both tables" do
    with_tenant(TENANT) do
      assert_db_rejects do
        # unscoped: under the tenant default scope insert_all! would
        # overwrite tenant_identifier with the scoped value.
        Corvid::CommunityReferral.unscoped.insert_all!([ raw_referral_row(tenant_identifier: "   ") ])
      end
      referral = initiate("tenant_chk")
      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(referral, tenant_identifier: "  ", sequence: 9)
        ])
      end
      assert_equal 1, history_count(referral)
    end
  end

  test "the database rejects a reason that does not match the destination and a from_status that does not match sequence" do
    with_tenant(TENANT) do
      referral = initiate("db_gate")

      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            referral,
            sequence: 2,
            from_status: "initiated",
            to_status: "declined",
            reason_code: nil
          )
        ])
      end
      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            referral,
            sequence: 2,
            from_status: "initiated",
            to_status: "unable_to_reach",
            reason_code: nil
          )
        ])
      end
      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            referral,
            sequence: 2,
            from_status: "initiated",
            to_status: "accepted",
            reason_code: "other"
          )
        ])
      end
      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            referral,
            sequence: 2,
            from_status: "initiated",
            to_status: "declined",
            reason_code: "no_contact_after_attempts"
          )
        ])
      end
      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            referral,
            sequence: 2,
            from_status: "initiated",
            to_status: "unable_to_reach",
            reason_code: "client_declined"
          )
        ])
      end
      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            referral,
            sequence: 2,
            from_status: nil,
            to_status: "accepted",
            reason_code: nil
          )
        ])
      end

      Corvid::CommunityReferral.unscoped.insert_all!([
        raw_referral_row(
          referral_identifier: "rf_411_seq_open",
          patient_identifier: "pt_411_seq_open"
        )
      ])
      bare = Corvid::CommunityReferral.unscoped.find_by!(referral_identifier: "rf_411_seq_open")
      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            bare,
            sequence: 1,
            from_status: "initiated",
            to_status: "initiated",
            reason_code: nil,
            occurred_at: T0
          )
        ])
      end

      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          referral,
          sequence: 2,
          from_status: "initiated",
          to_status: "declined",
          reason_code: "client_declined"
        )
      ])
      assert_equal 2, history_count(referral)
      assert_equal 0, history_count(bare)
    end
  end

  test "the database rejects a from_status and to_status pair that is not an allowed edge" do
    with_tenant(TENANT) do
      referral = initiate("edge")

      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            referral,
            sequence: 2,
            from_status: "initiated",
            to_status: "outcome_recorded",
            reason_code: nil
          )
        ])
      end
      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            referral,
            sequence: 2,
            from_status: "scheduled",
            to_status: "accepted",
            reason_code: nil
          )
        ])
      end
      assert_equal 1, history_count(referral)
    end
  end


  # -- read-only until corvid#1140 ------------------------------------------

  test "neither model can create, change or destroy a row in this slice" do
    with_tenant(TENANT) do
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        Corvid::CommunityReferral.create!(
          referral_identifier: "rf_411_ro", patient_identifier: "pt_411_ro",
          receiving_organization_identifier: ORG
        )
      end
      assert_equal 0, Corvid::CommunityReferral.unscoped.where(referral_identifier: "rf_411_ro").count

      referral = initiate("ro_existing")
      row = Corvid::CommunityReferralTransition.unscoped.find_by!(community_referral_id: referral.id)
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        Corvid::CommunityReferralTransition.create!(
          community_referral: referral, sequence: 2, from_status: "initiated",
          to_status: "accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour
        )
      end

      assert_refused { referral.update(status: "accepted") }
      assert_refused { referral.update_columns(status: "accepted") }
      assert_refused { referral.destroy }
      assert_refused { row.update(actor_identifier: "staff_411_2") }
      assert_refused { row.update_columns(to_status: "declined") }
      assert_refused { row.increment!(:sequence) }
      assert_refused { row.touch }
      assert_refused { row.destroy }
      assert_refused { row.delete }
      assert_refused { referral.delete }

      assert_equal "initiated", referral.reload.status
      assert_equal [ [ 1, nil, "initiated", STAFF ] ],
                   Corvid::CommunityReferralTransition.unscoped.where(community_referral_id: referral.id)
                     .pluck(:sequence, :from_status, :to_status, :actor_identifier)
    end
  end
end
