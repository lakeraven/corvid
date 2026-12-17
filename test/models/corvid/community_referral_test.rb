# frozen_string_literal: true

require "test_helper"

# corvid#411: tenant-scoped community referrals with allowed-transitions-only
# lifecycle, append-only history, and explicit tenant reads.
class Corvid::CommunityReferralTest < ActiveSupport::TestCase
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

  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  def initiate(suffix = "a", **extra)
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

  def assert_transition_refused(referral, to_status, **kwargs)
    status_before = referral.reload.status
    count_before = referral.transitions.count
    error = nil
    begin
      referral.transition!(to_status, **kwargs)
    rescue ActiveRecord::RecordInvalid, Corvid::CommunityReferral::TransitionNotAllowed => e
      error = e
    end
    assert error, "expected RecordInvalid or TransitionNotAllowed for transition to #{to_status}"
    referral.reload
    assert_equal status_before, referral.status, "status must not change"
    assert_equal count_before, referral.transitions.count, "history must not grow"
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

  # -- constants and schema -------------------------------------------------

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

  test "initiate! creates an initiated referral and first history row in one transaction" do
    with_tenant(TENANT) do
      referral = initiate
      referral.reload

      assert_equal TENANT, referral.tenant_identifier
      assert_equal "rf_411_a", referral.referral_identifier
      assert_equal "pt_411_a", referral.patient_identifier
      assert_equal ORG, referral.receiving_organization_identifier
      assert_equal FACILITY, referral.facility_identifier
      assert_equal "initiated", referral.status

      history = referral.transitions.order(:sequence).to_a
      assert_equal 1, history.size
      row = history.first
      assert_equal 1, row.sequence
      assert_nil row.from_status
      assert_equal "initiated", row.to_status
      assert_equal STAFF, row.actor_identifier
      assert_equal T0, row.occurred_at
      assert_nil row.reason_code
    end
  end

  test "initiate! without tenant context raises and writes nothing" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::CommunityReferral.initiate!(
        referral_identifier: "rf_411_none",
        patient_identifier: "pt_411_none",
        receiving_organization_identifier: ORG,
        actor_identifier: STAFF,
        occurred_at: T0
      )
    end
    assert_equal 0, Corvid::CommunityReferral.unscoped.count
    assert_equal 0, Corvid::CommunityReferralTransition.unscoped.count
  end

  test "referral_identifier is unique within a tenant but may repeat in another tenant" do
    with_tenant(TENANT) { initiate("dup") }

    with_tenant(TENANT) do
      assert_raises(ActiveRecord::RecordInvalid) do
        initiate("dup")
      end
      assert_db_rejects do
        Corvid::CommunityReferral.insert_all!([ raw_referral_row(referral_identifier: "rf_411_dup") ])
      end
    end

    with_tenant(OTHER_TENANT) do
      ref = initiate("dup")
      assert_equal "rf_411_dup", ref.referral_identifier
      assert_equal OTHER_TENANT, ref.tenant_identifier
    end
  end

  test "whitespace-only referral patient or receiving organization identifiers are refused" do
    with_tenant(TENANT) do
      {
        referral_identifier: "   ",
        patient_identifier: "pt_411_w",
        receiving_organization_identifier: ORG
      }.tap do |attrs|
        err = assert_raises(ActiveRecord::RecordInvalid) do
          Corvid::CommunityReferral.initiate!(attrs.merge(actor_identifier: STAFF, occurred_at: T0))
        end
        assert err.record.errors[:referral_identifier].any?
      end

      err = assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::CommunityReferral.initiate!(
          referral_identifier: "rf_411_w",
          patient_identifier: "  ",
          receiving_organization_identifier: ORG,
          actor_identifier: STAFF,
          occurred_at: T0
        )
      end
      assert err.record.errors[:patient_identifier].any?

      err = assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::CommunityReferral.initiate!(
          referral_identifier: "rf_411_w2",
          patient_identifier: "pt_411_w2",
          receiving_organization_identifier: "  ",
          actor_identifier: STAFF,
          occurred_at: T0
        )
      end
      assert err.record.errors[:receiving_organization_identifier].any?
    end
  end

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

  # -- allowed transitions and happy path -----------------------------------

  test "the full happy path records each transition in history" do
    with_tenant(TENANT) do
      referral = initiate
      referral.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      referral.transition!("scheduled", actor_identifier: STAFF, occurred_at: T0 + 2.hours)
      referral.transition!("delivered", actor_identifier: STAFF, occurred_at: T0 + 3.hours)
      referral.transition!("outcome_recorded", actor_identifier: STAFF, occurred_at: T0 + 4.hours)

      referral.reload
      assert_equal "outcome_recorded", referral.status
      steps = referral.transitions.order(:sequence).pluck(:from_status, :to_status, :sequence)
      assert_equal(
        [
          [ nil, "initiated", 1 ],
          [ "initiated", "accepted", 2 ],
          [ "accepted", "scheduled", 3 ],
          [ "scheduled", "delivered", 4 ],
          [ "delivered", "outcome_recorded", 5 ]
        ],
        steps
      )
      assert referral.delivery_recorded?
      assert referral.status_confirmed?
    end
  end

  test "declined and unable_to_reach are allowed directly from initiated with a reason code" do
    with_tenant(TENANT) do
      declined = initiate("dec_path")
      declined.transition!(
        "declined", actor_identifier: STAFF, occurred_at: T0 + 1.hour, reason_code: "capacity_full"
      )
      assert_equal "declined", declined.reload.status

      unreachable = initiate("unr_path")
      unreachable.transition!(
        "unable_to_reach",
        actor_identifier: STAFF,
        occurred_at: T0 + 1.hour,
        reason_code: "client_relocated"
      )
      assert_equal "unable_to_reach", unreachable.reload.status
    end
  end

  # -- refused transitions --------------------------------------------------

  test "disallowed transitions raise TransitionNotAllowed and change nothing" do
    with_tenant(TENANT) do
      referral = initiate
      %w[scheduled delivered outcome_recorded].each do |to|
        assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
          referral.transition!(to, actor_identifier: STAFF, occurred_at: T0 + 1.hour)
        end
        referral.reload
        assert_equal "initiated", referral.status
        assert_equal 1, referral.transitions.count
      end
    end
  end

  test "nil or unknown to_status is refused" do
    with_tenant(TENANT) do
      referral = initiate
      assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
        referral.transition!(nil, actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      end
      assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
        referral.transition!("cancelled", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      end
    end
  end

  test "self-transitions are refused" do
    with_tenant(TENANT) do
      referral = initiate
      assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
        referral.transition!("initiated", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      end
    end
  end

  test "transitions out of terminal statuses are refused" do
    with_tenant(TENANT) do
      declined = initiate("dec")
      declined.transition!("declined", actor_identifier: STAFF, occurred_at: T0 + 1.hour, reason_code: "other")

      assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
        declined.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 2.hours)
      end
    end
  end

  test "skipping statuses is refused" do
    with_tenant(TENANT) do
      referral = initiate
      assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
        referral.transition!("delivered", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      end

      referral.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
        referral.transition!("delivered", actor_identifier: STAFF, occurred_at: T0 + 2.hours)
      end

      referral.transition!("scheduled", actor_identifier: STAFF, occurred_at: T0 + 3.hours)
      assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
        referral.transition!("outcome_recorded", actor_identifier: STAFF, occurred_at: T0 + 4.hours)
      end
    end
  end

  # -- reason codes on decline and unable_to_reach --------------------------

  test "declined requires a decline reason and unable_to_reach requires an unreachable reason" do
    with_tenant(TENANT) do
      referral = initiate
      assert_transition_refused(referral, "declined", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      assert_transition_refused(
        referral, "declined", actor_identifier: STAFF, occurred_at: T0 + 1.hour, reason_code: "ghosted"
      )
      referral.transition!("declined", actor_identifier: STAFF, occurred_at: T0 + 1.hour, reason_code: "other")
      assert_equal "declined", referral.reload.status

      referral2 = initiate("b")
      assert_transition_refused(referral2, "unable_to_reach", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      referral2.transition!(
        "unable_to_reach",
        actor_identifier: STAFF,
        occurred_at: T0 + 1.hour,
        reason_code: "invalid_contact_information"
      )
    end
  end

  test "reason_code on non-decline transitions is refused" do
    with_tenant(TENANT) do
      referral = initiate
      assert_transition_refused(
        referral, "accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour, reason_code: "other"
      )
    end
  end

  # -- actor and occurred_at ------------------------------------------------

  test "transition requires a non-blank actor_identifier" do
    with_tenant(TENANT) do
      referral = initiate
      [ nil, "", "   " ].each do |blank|
        assert_transition_refused(referral, "accepted", actor_identifier: blank, occurred_at: T0 + 1.hour)
      end
    end
  end

  test "occurred_at must be a time not more than five minutes ahead and not before prior history" do
    with_tenant(TENANT) do
      referral = initiate
      travel_to(T0) do
        assert_transition_refused(referral, "accepted", actor_identifier: STAFF, occurred_at: "2026-03-02")
        assert_transition_refused(referral, "accepted", actor_identifier: STAFF, occurred_at: Date.new(2026, 3, 2))
        assert_transition_refused(referral, "accepted", actor_identifier: STAFF, occurred_at: T0 + 6.minutes)
        assert transition_succeeds(
          referral, "accepted", actor_identifier: STAFF, occurred_at: T0 + 4.minutes
        )
      end

      referral.reload
      assert_transition_refused(referral, "scheduled", actor_identifier: STAFF, occurred_at: T0 - 1.hour)
    end
  end

  def transition_succeeds(referral, to_status, **kwargs)
    referral.transition!(to_status, **kwargs)
    true
  rescue StandardError
    false
  end

  test "a successful transition appends history with incremented sequence" do
    with_tenant(TENANT) do
      referral = initiate
      referral.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour, reason_code: nil)
      row = referral.transitions.order(:sequence).last
      assert_equal 2, row.sequence
      assert_equal "initiated", row.from_status
      assert_equal "accepted", row.to_status
      assert_equal "accepted", referral.reload.status
    end
  end

  # -- row lock / stale in-memory state -------------------------------------

  test "concurrent transitions re-read status under lock" do
    with_tenant(TENANT) do
      referral = initiate
      a = Corvid::CommunityReferral.find(referral.id)
      b = Corvid::CommunityReferral.find(referral.id)

      a.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      assert_raises(Corvid::CommunityReferral::TransitionNotAllowed) do
        b.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 2.hours)
      end
      assert_equal 2, referral.reload.transitions.count

      b.transition!("scheduled", actor_identifier: STAFF, occurred_at: T0 + 3.hours)
      assert_equal "scheduled", referral.reload.status
      assert_equal 3, referral.transitions.count
    end
  end

  # -- history and read helpers ---------------------------------------------

  test "history returns tenant-filtered transitions ordered by sequence" do
    with_tenant(TENANT) do
      referral = initiate
      referral.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)

      ids = referral.history.pluck(:id)
      assert_equal ids, referral.history.order(:sequence).pluck(:id)
      assert referral.history.all? { |t| t.tenant_identifier == TENANT }
    end
  end

  test "delivery_recorded? follows history not the status column alone" do
    with_tenant(TENANT) do
      referral = initiate
      refute referral.delivery_recorded?

      forced = initiate("forced")
      forced.update_columns(status: "delivered")
      refute forced.reload.delivery_recorded?

      scheduled = initiate("sched")
      refute scheduled.delivery_recorded?

      walk = initiate("walk")
      walk.transition!("accepted", actor_identifier: STAFF, occurred_at: T0 + 1.hour)
      walk.transition!("scheduled", actor_identifier: STAFF, occurred_at: T0 + 2.hours)
      walk.transition!("delivered", actor_identifier: STAFF, occurred_at: T0 + 3.hours)
      assert walk.delivery_recorded?

      walk.transition!("outcome_recorded", actor_identifier: STAFF, occurred_at: T0 + 4.hours)
      assert walk.reload.delivery_recorded?
    end
  end

  test "status_confirmed? is false when status column disagrees with latest history" do
    with_tenant(TENANT) do
      referral = initiate
      assert referral.status_confirmed?

      referral.update_columns(status: "accepted")
      refute referral.reload.status_confirmed?

      Corvid::CommunityReferral.unscoped.insert_all!([ raw_referral_row(
        referral_identifier: "rf_411_bare",
        status: "initiated"
      ) ])
      bare = Corvid::CommunityReferral.find_by!(referral_identifier: "rf_411_bare")
      refute bare.status_confirmed?
    end
  end

  # -- open_loops -----------------------------------------------------------

  test "open_loops returns non-terminal referrals for the explicit tenant oldest first" do
    with_tenant(TENANT) do
      travel_to(T0) { @first = initiate("loop1") }
      travel_to(T0 + 1.day) { @second = initiate("loop2") }
      @second.transition!("declined", actor_identifier: STAFF, occurred_at: T0 + 1.day + 1.hour, reason_code: "other")
    end

    loops = Corvid::CommunityReferral.open_loops(tenant_identifier: TENANT)
    assert_equal [ @first.id ], loops.pluck(:id)
    assert_equal @first.created_at, loops.first.created_at
  end

  test "open_loops does not leak rows from the ambient tenant when another tenant is passed" do
    with_tenant(TENANT) { initiate("ambient") }

    with_tenant(TENANT) do
      rows = Corvid::CommunityReferral.open_loops(tenant_identifier: OTHER_TENANT)
      assert_empty rows.select { |r| r.tenant_identifier == TENANT }
    end
  end

  test "open_loops raises ArgumentError for nil or blank tenant_identifier" do
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::CommunityReferral.open_loops(tenant_identifier: nil) }
      assert_raises(ArgumentError) { Corvid::CommunityReferral.open_loops(tenant_identifier: "") }
      assert_raises(ArgumentError) { Corvid::CommunityReferral.open_loops(tenant_identifier: "   ") }
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "another tenant's referral is not findable and its history is invisible" do
    other_id = nil
    with_tenant(OTHER_TENANT) { other_id = initiate("iso").id }

    with_tenant(TENANT) do
      assert_raises(ActiveRecord::RecordNotFound) { Corvid::CommunityReferral.find(other_id) }
      assert_equal 0, Corvid::CommunityReferralTransition.count
    end
  end
end
