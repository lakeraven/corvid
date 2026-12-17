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

  test "initiate! rejects a non-Hash positional argument" do
    assert_raises(ArgumentError) { Corvid::CommunityReferral.initiate!("x") }
    assert_raises(ArgumentError) { Corvid::CommunityReferral.initiate!(:rf_411) }
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::CommunityReferral.initiate!([ "rf_411" ]) }
    end
    assert_equal 0, Corvid::CommunityReferral.unscoped.count
    assert_equal 0, Corvid::CommunityReferralTransition.unscoped.count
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
      # Sequence 2 is missing. scheduled -> delivered is an allowed edge, and
      # the chain is still unconfirmed, so this is not a recorded delivery.
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(skipped, sequence: 3, from_status: "scheduled", to_status: "delivered")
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
      # An opening whose to_status is not initiated is refused by the edge check.
      assert_db_rejects do
        Corvid::CommunityReferralTransition.unscoped.insert_all!([
          raw_transition_row(
            bad_open,
            sequence: 1,
            from_status: nil,
            to_status: "accepted",
            reason_code: nil,
            occurred_at: T0
          )
        ])
      end
      assert_equal 0, history_count(bad_open)
      assert_not bad_open.reload.status_confirmed?
    end
  end

  test "status_confirmed? is false when occurred_at moves backwards" do
    with_tenant(TENANT) do
      referral = initiate("back_time")
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          referral,
          sequence: 2,
          from_status: "initiated",
          to_status: "accepted",
          reason_code: nil,
          occurred_at: T0 - 1.minute
        )
      ])
      referral.update_columns(status: "accepted")
      assert_not referral.reload.status_confirmed?

      flat = initiate("flat_time")
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          flat,
          sequence: 2,
          from_status: "initiated",
          to_status: "accepted",
          reason_code: nil,
          occurred_at: T0
        )
      ])
      flat.update_columns(status: "accepted")
      assert flat.reload.status_confirmed?
    end
  end

  test "history status_confirmed? and delivery_recorded? require this referral's tenant" do
    referral = with_tenant(TENANT) do
      created = initiate("read_ctx")
      assert created.status_confirmed?
      assert_not created.delivery_recorded?
      assert_equal 1, created.history.count
      created
    end

    assert_raises(Corvid::MissingTenantContextError) { referral.history }
    assert_raises(Corvid::MissingTenantContextError) { referral.status_confirmed? }
    assert_raises(Corvid::MissingTenantContextError) { referral.delivery_recorded? }

    with_tenant(OTHER_TENANT) do
      assert_raises(ActiveRecord::RecordNotFound) { referral.history }
      assert_raises(ActiveRecord::RecordNotFound) { referral.status_confirmed? }
      assert_raises(ActiveRecord::RecordNotFound) { referral.delivery_recorded? }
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

  test "open_loops keeps a gapped terminal history and one whose latest row does not continue" do
    gapped = nil
    broken = nil
    confirmed = nil

    with_tenant(TENANT) do
      gapped = initiate("gap_loop")
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          gapped,
          sequence: 5,
          from_status: "scheduled",
          to_status: "declined",
          reason_code: "other",
          occurred_at: T0 + 5.hours
        )
      ])
      gapped.update_columns(status: "declined")

      broken = initiate("link_loop")
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          broken,
          sequence: 2,
          from_status: "scheduled",
          to_status: "declined",
          reason_code: "other",
          occurred_at: T0 + 2.hours
        )
      ])
      broken.update_columns(status: "declined")

      confirmed = initiate("gone_loop")
      confirmed.transition!(
        "declined",
        actor_identifier: STAFF,
        occurred_at: T0 + 1.hour,
        reason_code: "other"
      )

      assert_not gapped.reload.status_confirmed?
      assert_not broken.reload.status_confirmed?
      assert confirmed.reload.status_confirmed?
    end

    ids = Corvid::CommunityReferral.open_loops(tenant_identifier: TENANT).pluck(:id)
    assert_includes ids, gapped.id
    assert_includes ids, broken.id
    assert_not_includes ids, confirmed.id
  end

  test "open_loops keeps a terminal history with a broken earlier link or a backwards time" do
    broken_link = nil
    backwards_time = nil
    clean_chain = nil

    with_tenant(TENANT) do
      broken_link = initiate("early_link_loop")
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          broken_link,
          sequence: 2,
          from_status: "initiated",
          to_status: "accepted",
          occurred_at: T0 + 1.hour
        ),
        raw_transition_row(
          broken_link,
          sequence: 3,
          from_status: "scheduled",
          to_status: "delivered",
          occurred_at: T0 + 2.hours
        ),
        raw_transition_row(
          broken_link,
          sequence: 4,
          from_status: "delivered",
          to_status: "outcome_recorded",
          occurred_at: T0 + 3.hours
        )
      ])
      broken_link.update_columns(status: "outcome_recorded")

      backwards_time = initiate("backwards_loop")
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          backwards_time,
          sequence: 2,
          from_status: "initiated",
          to_status: "accepted",
          occurred_at: T0 + 3.hours
        ),
        raw_transition_row(
          backwards_time,
          sequence: 3,
          from_status: "accepted",
          to_status: "scheduled",
          occurred_at: T0 + 1.hour
        ),
        raw_transition_row(
          backwards_time,
          sequence: 4,
          from_status: "scheduled",
          to_status: "delivered",
          occurred_at: T0 + 4.hours
        ),
        raw_transition_row(
          backwards_time,
          sequence: 5,
          from_status: "delivered",
          to_status: "outcome_recorded",
          occurred_at: T0 + 5.hours
        )
      ])
      backwards_time.update_columns(status: "outcome_recorded")

      clean_chain = initiate("clean_chain_loop")
      clean_chain.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      clean_chain.transition!("scheduled", actor_identifier: STAFF, occurred_at: T0 + 2.hours)
      clean_chain.transition!("delivered", actor_identifier: STAFF, occurred_at: T0 + 3.hours)
      clean_chain.transition!("outcome_recorded", actor_identifier: STAFF, occurred_at: T0 + 4.hours)

      assert_not broken_link.reload.status_confirmed?
      assert_not backwards_time.reload.status_confirmed?
      assert clean_chain.reload.status_confirmed?
    end

    ids = Corvid::CommunityReferral.open_loops(tenant_identifier: TENANT).pluck(:id)
    assert_includes ids, broken_link.id
    assert_includes ids, backwards_time.id
    assert_not_includes ids, clean_chain.id
  end

  test "open_loops keeps a terminal history with an infinite occurred_at" do
    future_inf = nil
    past_inf = nil

    with_tenant(TENANT) do
      future_inf = initiate("inf_loop")
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          future_inf,
          sequence: 2,
          from_status: "initiated",
          to_status: "declined",
          reason_code: "other",
          occurred_at: T0 + 1.hour
        )
      ])
      Corvid::CommunityReferralTransition.connection.execute(
        "UPDATE corvid_community_referral_transitions SET occurred_at = 'infinity' " \
        "WHERE community_referral_id = #{future_inf.id} AND sequence = 2"
      )
      future_inf.update_columns(status: "declined")

      past_inf = initiate("neg_inf_loop")
      Corvid::CommunityReferralTransition.connection.execute(
        "UPDATE corvid_community_referral_transitions SET occurred_at = '-infinity' " \
        "WHERE community_referral_id = #{past_inf.id} AND sequence = 1"
      )
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          past_inf,
          sequence: 2,
          from_status: "initiated",
          to_status: "declined",
          reason_code: "other",
          occurred_at: T0 + 1.hour
        )
      ])
      past_inf.update_columns(status: "declined")
    end

    ids = Corvid::CommunityReferral.open_loops(tenant_identifier: TENANT).pluck(:id)
    assert_includes ids, future_inf.id,
      "a terminal referral whose latest transition occurred_at is 'infinity' must stay in open_loops"
    assert_includes ids, past_inf.id,
      "a terminal referral whose opening transition occurred_at is '-infinity' must stay in open_loops"
  end

  test "status_confirmed? is false for a history with an infinite occurred_at" do
    with_tenant(TENANT) do
      future_inf = initiate("inf_confirm")
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          future_inf,
          sequence: 2,
          from_status: "initiated",
          to_status: "declined",
          reason_code: "other",
          occurred_at: T0 + 1.hour
        )
      ])
      Corvid::CommunityReferralTransition.connection.execute(
        "UPDATE corvid_community_referral_transitions SET occurred_at = 'infinity' " \
        "WHERE community_referral_id = #{future_inf.id} AND sequence = 2"
      )
      future_inf.update_columns(status: "declined")

      past_inf = initiate("neg_inf_confirm")
      Corvid::CommunityReferralTransition.connection.execute(
        "UPDATE corvid_community_referral_transitions SET occurred_at = '-infinity' " \
        "WHERE community_referral_id = #{past_inf.id} AND sequence = 1"
      )
      Corvid::CommunityReferralTransition.unscoped.insert_all!([
        raw_transition_row(
          past_inf,
          sequence: 2,
          from_status: "initiated",
          to_status: "declined",
          reason_code: "other",
          occurred_at: T0 + 1.hour
        )
      ])
      past_inf.update_columns(status: "declined")

      assert_not future_inf.reload.status_confirmed?,
        "a history whose latest occurred_at is 'infinity' must not be confirmed"
      assert_not past_inf.reload.status_confirmed?,
        "a history whose opening occurred_at is '-infinity' must not be confirmed"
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

  test "a transition row's attributes cannot be changed by update_attribute" do
    with_tenant(TENANT) do
      referral = initiate("tx_imm")
      row = referral.transitions.first
      assert_equal false, row.update_attribute(:tenant_identifier, OTHER_TENANT)
      assert_equal false, row.save(validate: false)
      assert_equal TENANT, Corvid::CommunityReferralTransition.unscoped.find(row.id).tenant_identifier
    end
  end

  test "a persisted transition is read-only and initiate! and transition! still append" do
    with_tenant(TENANT) do
      assert_not Corvid::CommunityReferralTransition.new.readonly?

      referral = initiate("locked")
      referral.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      assert_equal 2, history_count(referral)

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

      referral.transition!("scheduled", actor_identifier: STAFF, occurred_at: T0 + 2.hours)
      assert_equal "scheduled", referral.reload.status
      assert_equal 3, history_count(referral)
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

  test "actor_identifier and reason_code are refused unless they are strings and nothing is written" do
    with_tenant(TENANT) do
      assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::CommunityReferral.initiate!(
          referral_identifier: "rf_411_cast_init",
          patient_identifier: "pt_411_cast_init",
          receiving_organization_identifier: ORG,
          actor_identifier: true,
          occurred_at: T0
        )
      end
      assert_not Corvid::CommunityReferral.unscoped.exists?(referral_identifier: "rf_411_cast_init")

      referral = initiate("cast")
      [ true, 5 ].each do |actor|
        assert_raises(ActiveRecord::RecordInvalid) do
          referral.transition!("accepted", actor_identifier: actor, occurred_at: T0 + 1.hour)
        end
      end
      assert_raises(ActiveRecord::RecordInvalid) do
        referral.transition!(
          "declined",
          actor_identifier: STAFF,
          occurred_at: T0 + 1.hour,
          reason_code: :other
        )
      end
      assert_equal "initiated", referral.reload.status
      assert_equal 1, history_count(referral)
      assert_not Corvid::CommunityReferralTransition.unscoped.exists?(actor_identifier: "t")
      assert_not Corvid::CommunityReferralTransition.unscoped.exists?(actor_identifier: "5")
    end
  end
end
