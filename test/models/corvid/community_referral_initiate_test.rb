# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"

# corvid#1140 (part of corvid#411): initiate! writes the referral and its
# sequence-1 history row in one savepoint, and raises before any write when
# no tenant is set. Tests are taken from PR #1098 with their assertions
# unchanged.
class Corvid::CommunityReferralInitiateTest < ActiveSupport::TestCase
  include DbConstraintHelpers

  TENANT = "tnt_411"
  OTHER_TENANT = "tnt_411_other"
  FACILITY = "fac_411"
  STAFF = "staff_411_1"
  ORG = "org_411_a"
  T0 = Time.utc(2026, 3, 2, 15, 0, 0)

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

  test "initiate! rejects a non-Hash positional argument" do
    assert_raises(ArgumentError) { Corvid::CommunityReferral.initiate!("x") }
    assert_raises(ArgumentError) { Corvid::CommunityReferral.initiate!(:rf_411) }
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::CommunityReferral.initiate!([ "rf_411" ]) }
    end
    assert_equal 0, Corvid::CommunityReferral.unscoped.count
    assert_equal 0, Corvid::CommunityReferralTransition.unscoped.count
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

  # -- relation scope cannot steer the write --------------------------------

  def assert_nothing_in_other_tenant
    assert_equal 0, Corvid::CommunityReferral.unscoped.where(tenant_identifier: OTHER_TENANT).count
    assert_equal 0, Corvid::CommunityReferralTransition.unscoped.where(tenant_identifier: OTHER_TENANT).count
  end

  def assert_written_only_in_current_tenant
    Corvid::CommunityReferral.unscoped.find_each do |referral|
      assert_equal TENANT, referral.tenant_identifier
      history = Corvid::CommunityReferralTransition.unscoped.where(community_referral_id: referral.id).to_a
      assert_equal 1, history.size
      assert_equal TENANT, history.first.tenant_identifier
    end
  end

  test "initiate! writes only into the current tenant whatever scope it is called on" do
    scoped_calls = [
      -> { Corvid::CommunityReferral.where(tenant_identifier: OTHER_TENANT) },
      -> { Corvid::CommunityReferral.create_with(tenant_identifier: OTHER_TENANT) }
    ]
    scoped_calls.each_with_index do |relation, index|
      with_tenant(TENANT) do
        begin
          relation.call.initiate!(
            referral_identifier: "rf_411_scope_#{index}",
            patient_identifier: "pt_411_scope_#{index}",
            receiving_organization_identifier: ORG,
            actor_identifier: STAFF,
            occurred_at: T0
          )
        rescue ActiveRecord::ActiveRecordError, ArgumentError
          nil
        end
      end
      assert_nothing_in_other_tenant
      assert_written_only_in_current_tenant
    end

    with_tenant(TENANT) do
      begin
        Corvid::CommunityReferral.unscoped do
          Corvid::CommunityReferral.where(tenant_identifier: OTHER_TENANT).initiate!(
            referral_identifier: "rf_411_scope_unscoped",
            patient_identifier: "pt_411_scope_unscoped",
            receiving_organization_identifier: ORG,
            actor_identifier: STAFF,
            occurred_at: T0
          )
        end
      rescue ActiveRecord::ActiveRecordError, ArgumentError
        nil
      end
    end
    assert_nothing_in_other_tenant
    assert_written_only_in_current_tenant
  end

  test "initiate! does not take created_at from a scope" do
    backdated = T0 - 5.years
    [
      -> { Corvid::CommunityReferral.create_with(created_at: backdated) },
      -> { Corvid::CommunityReferral.where(created_at: backdated) }
    ].each_with_index do |relation, index|
      with_tenant(TENANT) do
        referral = begin
          relation.call.initiate!(
            referral_identifier: "rf_411_created_#{index}",
            patient_identifier: "pt_411_created_#{index}",
            receiving_organization_identifier: ORG,
            actor_identifier: STAFF,
            occurred_at: T0
          )
        rescue ActiveRecord::ActiveRecordError, ArgumentError
          nil
        end

        if referral
          stored = Corvid::CommunityReferral.unscoped.find(referral.id).created_at
          assert_in_delta Time.current.to_f, stored.to_f, 60, "created_at came from the scope: #{stored}"
        else
          assert_equal 0, Corvid::CommunityReferral.unscoped.where(referral_identifier: "rf_411_created_#{index}").count
          assert_equal 0, Corvid::CommunityReferralTransition.unscoped.count
        end
      end
    end
  end
end
