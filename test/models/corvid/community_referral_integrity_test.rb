# frozen_string_literal: true

require "test_helper"

# corvid#411 integrity: history cannot be forged, status and identifiers cannot
# move outside the referral's own writers, and open loops fail closed.
class Corvid::CommunityReferralIntegrityTest < ActiveSupport::TestCase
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
      sequence: 2,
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

  # -- status cannot change outside transition! -----------------------------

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

  # -- history rows ---------------------------------------------------------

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

  test "an authorized history write still refuses a skip, a gap, a bad opening, and a status mismatch" do
    with_tenant(TENANT) do
      referral = initiate("chain_guard")
      assert_raises(ActiveRecord::RecordInvalid) do
        referral.send(:writing_history) do
          referral.transitions.create!(
            tenant_identifier: TENANT,
            sequence: 2,
            from_status: "initiated",
            to_status: "delivered",
            actor_identifier: STAFF,
            occurred_at: T0 + 1.hour,
            reason_code: nil
          )
        end
      end
      assert_raises(ActiveRecord::RecordInvalid) do
        referral.send(:writing_history) do
          referral.transitions.create!(
            tenant_identifier: TENANT,
            sequence: 3,
            from_status: "initiated",
            to_status: "accepted",
            actor_identifier: STAFF,
            occurred_at: T0 + 1.hour,
            reason_code: nil
          )
        end
      end

      Corvid::CommunityReferral.insert_all!([
        raw_referral_row(referral_identifier: "rf_411_bare_open", patient_identifier: "pt_411_bare_open")
      ])
      bare = Corvid::CommunityReferral.find_by!(referral_identifier: "rf_411_bare_open")
      assert_raises(ActiveRecord::RecordInvalid) do
        bare.send(:writing_history) do
          bare.transitions.create!(
            tenant_identifier: TENANT,
            sequence: 1,
            from_status: "accepted",
            to_status: "initiated",
            actor_identifier: STAFF,
            occurred_at: T0,
            reason_code: nil
          )
        end
      end
      assert_equal 0, history_count(bare)

      referral.update_columns(status: "accepted")
      assert_raises(ActiveRecord::RecordInvalid) do
        referral.send(:writing_history) do
          referral.transitions.create!(
            tenant_identifier: TENANT,
            sequence: 2,
            from_status: "initiated",
            to_status: "accepted",
            actor_identifier: STAFF,
            occurred_at: T0 + 1.hour,
            reason_code: nil
          )
        end
      end
      assert_equal 1, history_count(referral)
    end
  end

  test "transition! refuses a step the history does not continue" do
    with_tenant(TENANT) do
      referral = initiate("stale_col")
      referral.update_columns(status: "accepted")
      referral.reload
      assert_raises(ActiveRecord::RecordInvalid) do
        referral.transition!("scheduled", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      end
      assert_equal "accepted", Corvid::CommunityReferral.unscoped.find(referral.id).status
      assert_equal 1, history_count(referral)
    end
  end

  # -- confirmation and delivery --------------------------------------------

  test "a real chain confirms and delivery requires delivered or outcome_recorded" do
    with_tenant(TENANT) do
      referral = initiate("real")
      assert referral.status_confirmed?
      assert_not referral.delivery_recorded?

      referral.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      assert referral.status_confirmed?
      assert_not referral.delivery_recorded?

      referral.transition!("scheduled", actor_identifier: STAFF, occurred_at: T0 + 2.hours)
      referral.transition!("delivered", actor_identifier: STAFF, occurred_at: T0 + 3.hours)
      assert referral.delivery_recorded?
      referral.transition!("outcome_recorded", actor_identifier: STAFF, occurred_at: T0 + 4.hours)
      assert referral.reload.status_confirmed?
      assert referral.delivery_recorded?
    end
  end

  test "status_confirmed? and delivery_recorded? are false when the history chain is inconsistent" do
    with_tenant(TENANT) do
      skipped = initiate("skipped")
      Corvid::CommunityReferralTransition.insert_all!([
        raw_transition_row(skipped, sequence: 2, from_status: "initiated", to_status: "delivered")
      ])
      skipped.update_columns(status: "delivered")
      skipped.reload
      assert_not skipped.status_confirmed?
      assert_not skipped.delivery_recorded?

      gapped = initiate("gapped")
      Corvid::CommunityReferralTransition.insert_all!([
        raw_transition_row(gapped, sequence: 3, from_status: "initiated", to_status: "accepted")
      ])
      gapped.update_columns(status: "accepted")
      assert_not gapped.reload.status_confirmed?

      Corvid::CommunityReferral.insert_all!([
        raw_referral_row(
          referral_identifier: "rf_411_bad_open",
          patient_identifier: "pt_411_bad_open",
          status: "initiated"
        )
      ])
      bad_open = Corvid::CommunityReferral.find_by!(referral_identifier: "rf_411_bad_open")
      Corvid::CommunityReferralTransition.insert_all!([
        raw_transition_row(
          bad_open,
          sequence: 1,
          from_status: "accepted",
          to_status: "initiated",
          occurred_at: T0
        )
      ])
      assert_not bad_open.status_confirmed?
    end
  end

  # -- open_loops -----------------------------------------------------------

  test "open_loops keeps an unconfirmed terminal referral and drops only a confirmed one" do
    with_tenant(TENANT) do
      travel_to(T0) { @older = initiate("older") }
      @older.update_columns(status: "declined")
      travel_to(T0 + 1.day) { @newer = initiate("newer") }
      @newer.transition!(
        "declined",
        actor_identifier: STAFF,
        occurred_at: T0 + 1.day + 1.hour,
        reason_code: "other"
      )
      travel_to(T0 + 2.days) { @open = initiate("still_open") }
    end

    assert_equal [ @older.id, @open.id ], Corvid::CommunityReferral.open_loops(tenant_identifier: TENANT).pluck(:id)
  end

  test "open_loops raises ArgumentError for a non-string tenant_identifier" do
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::CommunityReferral.open_loops(tenant_identifier: :tnt_411) }
      assert_raises(ArgumentError) { Corvid::CommunityReferral.open_loops(tenant_identifier: 411) }
    end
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

  test "a transition row's attributes cannot be changed by update_attribute" do
    with_tenant(TENANT) do
      referral = initiate("tx_imm")
      row = referral.transitions.first
      assert_equal false, row.update_attribute(:tenant_identifier, OTHER_TENANT)
      assert_equal false, row.save(validate: false)
      assert_equal TENANT, Corvid::CommunityReferralTransition.unscoped.find(row.id).tenant_identifier
    end
  end

  # -- savepoints and tenant context ----------------------------------------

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

  test "transition! raises when the tenant context is missing or different and writes nothing" do
    referral = with_tenant(TENANT) { initiate("ctx") }

    assert_raises(Corvid::MissingTenantContextError) do
      referral.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
    end

    with_tenant(OTHER_TENANT) do
      assert_raises(ActiveRecord::RecordNotFound) do
        referral.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      end
    end

    assert_equal "initiated", Corvid::CommunityReferral.unscoped.find(referral.id).status
    assert_equal 1, history_count(referral)
  end

  test "transition! refuses unsaved changes and a refused target does not stick in memory" do
    with_tenant(TENANT) do
      referral = initiate("dirty")
      referral.facility_identifier = "fac_411_unsaved"
      assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
        referral.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      end
      assert_equal "fac_411_unsaved", referral.facility_identifier
      assert_equal "initiated", referral.status
      assert_equal FACILITY, Corvid::CommunityReferral.unscoped.find(referral.id).facility_identifier
      assert_equal 1, history_count(referral)

      clean = initiate("clean_refuse")
      assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
        clean.transition!("delivered", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      end
      assert_equal "initiated", clean.status
      assert_equal "initiated", Corvid::CommunityReferral.unscoped.find(clean.id).status
    end
  end

  # -- database -------------------------------------------------------------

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
end
