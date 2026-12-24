# frozen_string_literal: true

require "test_helper"

# #1145 (part of #328): per-tenant, versioned alternate-resource policy
# registry with one rule type, payer_of_last_resort. Absence never verifies:
# no policy in force and more than one policy in force both resolve to a
# non-:resolved status, and another tenant's policy never applies.
class Corvid::AlternateResourcePolicyTest < ActiveSupport::TestCase
  TENANT = "tnt_arp_alpha"
  OTHER_TENANT = "tnt_arp_beta"
  NOW = "2025-06-15 12:00:00 UTC"
  DOS = Date.new(2025, 6, 15)

  # -- Constants and validations ---------------------------------------------

  test "RULE_TYPES is exactly payer_of_last_resort" do
    assert_equal %w[payer_of_last_resort], Corvid::AlternateResourcePolicy::RULE_TYPES
  end

  test "is tenant scoped" do
    assert_includes Corvid::AlternateResourcePolicy.ancestors, Corvid::TenantScoped
    assert_raises(Corvid::MissingTenantContextError) { Corvid::AlternateResourcePolicy.count }
  end

  test "valid with required fields" do
    with_tenant(TENANT) do
      policy = build_policy
      assert policy.valid?, policy.errors.full_messages.inspect
      assert_equal TENANT, policy.tenant_identifier
    end
  end

  test "requires policy_key" do
    with_tenant(TENANT) do
      policy = build_policy(policy_key: nil)
      refute policy.valid?
      assert policy.errors[:policy_key].any?
    end
  end

  test "requires version to be an integer greater than zero" do
    with_tenant(TENANT) do
      [ nil, 0, -1, 1.5 ].each do |bad|
        policy = build_policy(version: bad)
        refute policy.valid?, "version #{bad.inspect} must be invalid"
        assert policy.errors[:version].any?
      end
    end
  end

  test "requires rule_type in RULE_TYPES" do
    with_tenant(TENANT) do
      [ nil, "", "site_loosened", "PAYER_OF_LAST_RESORT" ].each do |bad|
        policy = build_policy(rule_type: bad)
        refute policy.valid?, "rule_type #{bad.inspect} must be invalid"
        assert policy.errors[:rule_type].any?
      end
    end
  end

  test "requires effective_on" do
    with_tenant(TENANT) do
      policy = build_policy(effective_on: nil)
      refute policy.valid?
      assert policy.errors[:effective_on].any?
    end
  end

  test "expires_on may be nil, equal to, or after effective_on but not before it" do
    with_tenant(TENANT) do
      assert build_policy(expires_on: nil).valid?
      assert build_policy(effective_on: DOS, expires_on: DOS).valid?
      assert build_policy(effective_on: DOS, expires_on: DOS + 1).valid?

      policy = build_policy(effective_on: DOS, expires_on: DOS - 1)
      refute policy.valid?
      assert policy.errors[:expires_on].any?
    end
  end

  # -- Database constraints --------------------------------------------------

  test "database rejects a rule_type outside RULE_TYPES" do
    assert_insert_rejected(row(rule_type: "site_loosened"))
  end

  test "database rejects version zero or negative" do
    assert_insert_rejected(row(version: 0))
    assert_insert_rejected(row(version: -3))
  end

  test "database rejects expires_on before effective_on" do
    assert_insert_rejected(row(effective_on: DOS, expires_on: DOS - 1))
  end

  test "database rejects NULL in required columns" do
    %i[tenant_identifier policy_key version rule_type effective_on].each do |column|
      assert_insert_rejected(row(column => nil))
    end
  end

  test "database rejects a duplicate tenant, policy_key and version" do
    Corvid::AlternateResourcePolicy.unscoped.insert_all!([ row ])
    assert_insert_rejected(row)
  end

  test "database allows the same policy_key and version in two tenants" do
    Corvid::AlternateResourcePolicy.unscoped.insert_all!([ row(tenant_identifier: TENANT) ])
    Corvid::AlternateResourcePolicy.unscoped.insert_all!([ row(tenant_identifier: OTHER_TENANT) ])

    assert_equal 2, Corvid::AlternateResourcePolicy.unscoped
      .where(policy_key: "federal_baseline", version: 1).count
  end

  # The CHECKs are the database's own guard, so they are exercised with a
  # class-level update_all, which bypasses the model (out of scope here).
  test "database rejects a row update that breaks a CHECK" do
    with_tenant(TENANT) do
      policy = create_policy!
      assert_db_rejects(policy, rule_type: "site_tightened")
      assert_db_rejects(policy, version: 0)
      assert_db_rejects(policy, expires_on: policy.effective_on - 1, expires_on_recorded_at: policy.created_at)
    end
  end

  # -- Retirement ------------------------------------------------------------
  #
  # The one change to a recorded policy is expires_on from nil to a date
  # through save or update, which records expires_on_recorded_at.

  RECORDED = Time.utc(2025, 6, 14, 10, 0, 0)
  RETIREMENT = Date.new(2025, 12, 31)
  BACKDATED_EXPIRY = Date.new(2025, 6, 14)

  test "ImmutablePolicyError is an ActiveRecord::ActiveRecordError" do
    assert_operator Corvid::AlternateResourcePolicy::ImmutablePolicyError, :<, ActiveRecord::ActiveRecordError
  end

  test "a persisted policy may set expires_on once from nil through update" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert policy.update(expires_on: RETIREMENT), policy.errors.full_messages.inspect
      policy.reload
      assert_equal RETIREMENT, policy.expires_on
      refute_nil policy.expires_on_recorded_at
    end
  end

  test "a persisted policy may set expires_on once from nil through save" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.expires_on = RETIREMENT
      assert policy.save, policy.errors.full_messages.inspect
      policy.reload
      assert_equal RETIREMENT, policy.expires_on
      refute_nil policy.expires_on_recorded_at
    end
  end

  test "a persisted policy may set expires_on once from nil through update!" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert_nothing_raised { policy.update!(expires_on: RETIREMENT) }
      assert_equal RETIREMENT, policy.reload.expires_on
    end
  end

  test "the policies table has an integer lock_version column, not null, default 0" do
    column = Corvid::AlternateResourcePolicy.columns_hash["lock_version"]
    refute_nil column, "corvid_alternate_resource_policies must have a lock_version column"
    assert_equal :integer, column.type
    refute column.null, "lock_version must be NOT NULL"
    assert_equal 0, column.default.to_i
    refute_nil column.default, "lock_version must default to 0"
  end

  # -- Expiry immutability after retirement (#1146) -------------------------
  #
  # After expires_on is set, at retirement or at creation, no instance save
  # may change, clear, or re-record it. Class-level update_all (as in
  # backdate_policy_recording!) stays allowed for fixtures.

  test "a retired policy refuses update! to an earlier or later expires_on" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload
      assert_refuses_expiry_mutation!(policy) { policy.update!(expires_on: RETIREMENT - 1) }
      assert_refuses_expiry_mutation!(policy) { policy.update(expires_on: RETIREMENT + 1) }
      assert_refuses_expiry_mutation!(policy) { policy.update!(expires_on: RETIREMENT + 1) }
    end
  end

  test "a retired policy refuses clearing expires_on through update or update!" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload
      assert_refuses_expiry_mutation!(policy) { policy.update(expires_on: nil) }
      assert_refuses_expiry_mutation!(policy) { policy.update!(expires_on: nil) }
    end
  end

  test "a retired policy refuses update_attribute and save with validate false on expiry fields" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload
      assert_refuses_expiry_mutation!(policy) { policy.update_attribute(:expires_on, RETIREMENT + 1) }
      policy.reload
      policy.expires_on = RETIREMENT + 1
      assert_refuses_expiry_mutation!(policy) { policy.save(validate: false) }
    end
  end

  test "a retired policy refuses changing expires_on_recorded_at through update!" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload
      earlier = policy.expires_on_recorded_at - 1.hour
      assert_refuses_expiry_mutation!(policy) { policy.update!(expires_on_recorded_at: earlier) }
    end
  end

  test "a policy without expires_on refuses setting expires_on_recorded_at on save" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert_nil policy.reload.expires_on_recorded_at
      policy.expires_on_recorded_at = database_now - 1.hour
      assert_raises(Corvid::AlternateResourcePolicy::ImmutablePolicyError) { policy.save! }
      assert_nil Corvid::AlternateResourcePolicy.where(id: policy.id).pick(:expires_on_recorded_at)
    end
  end

  test "a retired policy refuses update_column and update_columns on expiry fields" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload
      assert_refuses_expiry_mutation!(policy) { policy.update_column(:expires_on, RETIREMENT + 1) }
      assert_refuses_expiry_mutation!(policy) { policy.update_column(:expires_on_recorded_at, database_now - 1.day) }
      assert_refuses_expiry_mutation!(policy) do
        policy.update_columns(expires_on: RETIREMENT + 1, expires_on_recorded_at: database_now)
      end
    end
  end

  test "a policy created with an expiry refuses any instance save that changes expiry fields" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT)
      policy.reload
      assert_refuses_expiry_mutation!(policy) { policy.update!(expires_on: RETIREMENT + 1) }
      assert_refuses_expiry_mutation!(policy) { policy.update!(expires_on: nil) }
    end
  end

  test "saving a retired policy without touching expiry fields still succeeds" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload
      before_expires = policy.expires_on
      before_recorded = policy.expires_on_recorded_at

      assert policy.save, policy.errors.full_messages.inspect
      policy.reload
      assert_equal before_expires, policy.expires_on
      assert_equal before_recorded, policy.expires_on_recorded_at
    end
  end

  test "a retired policy refuses touch on expiry columns including with a time argument" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload
      touch_time = database_now - 1.day

      assert_refuses_expiry_mutation!(policy) { policy.touch(:expires_on_recorded_at) }
      assert_refuses_expiry_mutation!(policy) { policy.touch(:expires_on) }
      assert_refuses_expiry_mutation!(policy) { policy.touch("expires_on_recorded_at") }
      assert_refuses_expiry_mutation!(policy) { policy.touch("expires_on") }
      assert_refuses_expiry_mutation!(policy) { policy.touch(:expires_on, time: touch_time) }
      assert_refuses_expiry_mutation!(policy) { policy.touch(:expires_on_recorded_at, time: touch_time) }
      assert_refuses_expiry_mutation!(policy) { policy.touch("expires_on", time: touch_time) }
    end
  end

  test "a retired policy refuses touch_later on expiry columns when the transaction commits" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload

      assert_refuses_expiry_mutation!(policy) do
        Corvid::AlternateResourcePolicy.transaction do
          policy.touch_later(:expires_on_recorded_at)
        end
      end
      assert_refuses_expiry_mutation!(policy) do
        Corvid::AlternateResourcePolicy.transaction do
          policy.touch_later(:expires_on)
        end
      end
      assert_refuses_expiry_mutation!(policy) do
        Corvid::AlternateResourcePolicy.transaction do
          policy.touch_later("expires_on_recorded_at")
        end
      end
      assert_refuses_expiry_mutation!(policy) do
        Corvid::AlternateResourcePolicy.transaction do
          policy.touch_later("expires_on")
        end
      end
    end
  end

  test "a retired policy refuses increment! and decrement! on expires_on" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload

      assert_refuses_expiry_mutation!(policy) { policy.increment!(:expires_on) }
      assert_refuses_expiry_mutation!(policy) { policy.decrement!(:expires_on) }
    end
  end

  test "a retired policy refuses increment! and decrement! on version when touch names an expiry column" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload

      assert_refuses_expiry_mutation!(policy) { policy.increment!(:version, touch: :expires_on_recorded_at) }
      assert_refuses_expiry_mutation!(policy) { policy.decrement!(:version, touch: :expires_on_recorded_at) }
      assert_refuses_expiry_mutation!(policy) { policy.increment!(:version, touch: :expires_on) }
      assert_refuses_expiry_mutation!(policy) { policy.decrement!(:version, touch: "expires_on_recorded_at") }
    end
  end

  test "a retired policy plain touch succeeds and leaves expiry columns unchanged" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: RETIREMENT)
      policy.reload
      before_expires = policy.expires_on
      before_recorded = policy.expires_on_recorded_at

      assert policy.touch, "plain touch must succeed"
      policy.reload
      assert_equal before_expires, policy.expires_on
      assert_equal before_recorded, policy.expires_on_recorded_at
    end
  end

  test "after a refused expiry mutation resolve at as_of after retirement is unchanged" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.update!(expires_on: BACKDATED_EXPIRY)
      policy.reload
      as_of = database_now
      before = resolve_at(as_of)
      assert_equal :none_in_force, before.status,
        "precondition: backdated expiry is not in force on the date of service at as_of"
      assert_nil before.policy

      assert_refuses_expiry_mutation!(policy) { policy.update!(expires_on: nil) }

      after = resolve_at(as_of)
      assert_equal :none_in_force, after.status
      assert_nil after.policy
      assert_nil after.reason
    end
  end

  test "setting expires_on from two stale instances raises StaleObjectError and keeps the first" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      d1 = Date.new(2025, 12, 31)
      d2 = Date.new(2026, 6, 30)

      a = Corvid::AlternateResourcePolicy.find(policy.id)
      b = Corvid::AlternateResourcePolicy.find(policy.id)
      assert_nil a.expires_on
      assert_nil b.expires_on

      a.update!(expires_on: d1)
      assert_raises(ActiveRecord::StaleObjectError) { b.update(expires_on: d2) }
      assert_equal d1, Corvid::AlternateResourcePolicy.find(policy.id).expires_on
    end
  end

  # -- Recorded moments come from the database clock -------------------------
  #
  # Owner decision 3: created_at, updated_at on create, and
  # expires_on_recorded_at are the database's own clock at the write. The
  # app clock (travel_to) and caller values do not move them.

  CLOCK_TOLERANCE = 5.seconds
  FAR_PAST = Time.utc(2019, 3, 1, 9, 0, 0)
  FAR_FUTURE = Time.utc(2031, 9, 1, 9, 0, 0)

  test "created_at and updated_at on create come from the database clock, not travel_to" do
    with_tenant(TENANT) do
      [ FAR_PAST, FAR_FUTURE ].each_with_index do |travelled, index|
        policy = travel_to(travelled) { create_policy!(policy_key: "travelled_#{index}") }
        policy.reload

        assert_recorded_now policy.created_at, "created_at under travel_to(#{travelled})"
        assert_recorded_now policy.updated_at, "updated_at under travel_to(#{travelled})"
      end
    end
  end

  test "a caller-supplied created_at on create is ignored and the database clock is stored" do
    with_tenant(TENANT) do
      claimed = database_now - 1.year
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), created_at: claimed, updated_at: claimed)
      policy.reload

      assert_recorded_now policy.created_at, "created_at"
      assert_recorded_now policy.updated_at, "updated_at"
    end
  end

  test "a caller-supplied created_at under travel_to is ignored too" do
    with_tenant(TENANT) do
      policy = travel_to(FAR_FUTURE) do
        create_policy!(effective_on: Date.new(2025, 1, 1), created_at: FAR_PAST, updated_at: FAR_PAST)
      end
      assert_recorded_now policy.reload.created_at, "created_at"
    end
  end

  test "the policies table has a nullable datetime expires_on_recorded_at column" do
    Corvid::AlternateResourcePolicy.reset_column_information
    column = Corvid::AlternateResourcePolicy.columns_hash["expires_on_recorded_at"]
    refute_nil column, "corvid_alternate_resource_policies must have an expires_on_recorded_at column"
    assert_equal :datetime, column.type
    assert column.null, "expires_on_recorded_at must be nullable"
  end

  test "creating a policy with expires_on records expires_on_recorded_at at created_at" do
    with_tenant(TENANT) do
      policy = travel_to(FAR_FUTURE) do
        create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT)
      end
      policy.reload
      refute_nil policy.expires_on_recorded_at
      assert_equal policy.created_at, policy.expires_on_recorded_at
      assert_recorded_now policy.expires_on_recorded_at, "expires_on_recorded_at"
    end
  end

  test "creating a policy without expires_on leaves expires_on_recorded_at nil" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert_nil policy.reload.expires_on_recorded_at
    end
  end

  test "setting expires_on from nil records expires_on_recorded_at from the database clock at the update" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      backdate_policy_recording!(policy, to: database_now - 1.hour)

      [ FAR_PAST, FAR_FUTURE ].each do |travelled|
        fresh = Corvid::AlternateResourcePolicy.find(policy.id)
        Corvid::AlternateResourcePolicy.transaction(requires_new: true) do
          travel_to(travelled) { assert fresh.update(expires_on: BACKDATED_EXPIRY), fresh.errors.full_messages.inspect }
          fresh.reload

          assert_recorded_now fresh.expires_on_recorded_at, "expires_on_recorded_at under travel_to(#{travelled})"
          assert_operator fresh.expires_on_recorded_at, :>, fresh.created_at + 59.minutes
          raise ActiveRecord::Rollback
        end
      end
    end
  end

  test "a caller-supplied expires_on_recorded_at on create is ignored" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT,
        expires_on_recorded_at: database_now - 1.year)
      policy.reload
      assert_equal policy.created_at, policy.expires_on_recorded_at
    end
  end

  test "a caller-supplied expires_on_recorded_at on create without expires_on is ignored" do
    with_tenant(TENANT) do
      policy = build_policy(effective_on: Date.new(2025, 1, 1), expires_on_recorded_at: database_now - 1.year)
      assert policy.save, policy.errors.full_messages.inspect
      assert policy.persisted?
      assert_nil Corvid::AlternateResourcePolicy.where(id: policy.id).pick(:expires_on_recorded_at)
    end
  end

  test "a caller-supplied expires_on_recorded_at on the update that sets expires_on is overwritten" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      backdate_policy_recording!(policy, to: database_now - 1.hour)
      claimed = policy.created_at + 1.minute

      assert policy.update(expires_on: BACKDATED_EXPIRY, expires_on_recorded_at: claimed),
        policy.errors.full_messages.inspect
      policy.reload
      assert_equal BACKDATED_EXPIRY, policy.expires_on
      refute_equal claimed, policy.expires_on_recorded_at
      assert_recorded_now policy.expires_on_recorded_at, "expires_on_recorded_at"
    end
  end

  test "database accepts a row whose expires_on_recorded_at equals created_at" do
    Corvid::AlternateResourcePolicy.unscoped.insert_all!([
      row(effective_on: DOS, expires_on: DOS, expires_on_recorded_at: RECORDED, created_at: RECORDED)
    ])
    assert_equal 1, Corvid::AlternateResourcePolicy.unscoped.where(expires_on_recorded_at: RECORDED).count
  end

  test "database rejects expires_on without expires_on_recorded_at" do
    assert_insert_rejected(row(effective_on: DOS, expires_on: DOS, expires_on_recorded_at: nil))
  end

  test "database rejects expires_on_recorded_at without expires_on" do
    assert_insert_rejected(row(expires_on: nil, expires_on_recorded_at: RECORDED, created_at: RECORDED))
  end

  test "database rejects expires_on_recorded_at earlier than created_at" do
    assert_insert_rejected(
      row(effective_on: DOS, expires_on: DOS, created_at: RECORDED, expires_on_recorded_at: RECORDED - 1.second)
    )
  end

  # -- resolve: in force -----------------------------------------------------
  #
  # as_of is the database clock read after the policies are recorded, so it
  # is at or after every created_at and before the clock at resolve.

  test "resolve returns the one policy in force" do
    policy = with_tenant(TENANT) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

    resolution = with_tenant(TENANT) { resolve(TENANT) }
    assert_equal :resolved, resolution.status
    assert_equal policy, resolution.policy
  end

  test "resolve includes a policy taking effect on the date of service" do
    starts = with_tenant(TENANT) { create_policy!(policy_key: "starts_today", effective_on: DOS) }
    with_tenant(TENANT) do
      resolution = resolve(TENANT)
      assert_equal :resolved, resolution.status
      assert_equal starts, resolution.policy
    end
  end

  test "resolve includes a policy expiring on the date of service" do
    ends = with_tenant(TENANT) do
      create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: DOS)
    end
    with_tenant(TENANT) do
      resolution = resolve(TENANT)
      assert_equal :resolved, resolution.status
      assert_equal ends, resolution.policy
    end
  end

  # -- resolve: absence never verifies ---------------------------------------

  test "resolve with no policy at all is none_in_force" do
    resolution = with_tenant(TENANT) { resolve(TENANT) }
    assert_equal :none_in_force, resolution.status
    assert_nil resolution.policy
  end

  test "resolve ignores an expired policy" do
    with_tenant(TENANT) do
      create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: DOS - 1)
      resolution = resolve(TENANT)
      assert_equal :none_in_force, resolution.status
      assert_nil resolution.policy
    end
  end

  test "resolve ignores a policy that takes effect after the date of service" do
    with_tenant(TENANT) do
      create_policy!(effective_on: DOS + 1)
      resolution = resolve(TENANT)
      assert_equal :none_in_force, resolution.status
      assert_nil resolution.policy
    end
  end

  test "resolve ignores a policy recorded after as_of" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      recorded = policy.reload.created_at

      resolution = resolve_at(recorded - 1.second)
      assert_equal :none_in_force, resolution.status
      assert_nil resolution.policy

      at_creation = resolve_at(recorded)
      assert_equal :resolved, at_creation.status
      assert_equal policy, at_creation.policy
    end
  end

  test "resolve with two policies of different keys in force is ambiguous" do
    with_tenant(TENANT) do
      create_policy!(policy_key: "federal_baseline", effective_on: Date.new(2025, 1, 1))
      create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 3, 1))

      resolution = resolve(TENANT)
      assert_equal :ambiguous, resolution.status
      assert_nil resolution.policy
    end
  end

  test "resolve with two versions of one key both in force is ambiguous" do
    with_tenant(TENANT) do
      create_policy!(version: 1, effective_on: Date.new(2025, 1, 1))
      create_policy!(version: 2, effective_on: Date.new(2025, 3, 1))

      resolution = resolve(TENANT)
      assert_equal :ambiguous, resolution.status
      assert_nil resolution.policy
    end
  end

  test "resolve with a superseded version expired is resolved to the newer version" do
    with_tenant(TENANT) do
      create_policy!(version: 1, effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 2, 28))
      v2 = create_policy!(version: 2, effective_on: Date.new(2025, 3, 1))

      resolution = resolve(TENANT)
      assert_equal :resolved, resolution.status
      assert_equal v2, resolution.policy
    end
  end

  # -- resolve: tenant isolation ---------------------------------------------

  test "resolve never returns another tenant's policy" do
    with_tenant(OTHER_TENANT) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

    resolution = with_tenant(TENANT) { resolve(TENANT) }
    assert_equal :none_in_force, resolution.status
    assert_nil resolution.policy
  end

  test "resolve never returns another tenant's policy even with that tenant's context set" do
    with_tenant(OTHER_TENANT) do
      create_policy!(effective_on: Date.new(2025, 1, 1))

      resolution = resolve(TENANT)
      assert_equal :indeterminate, resolution.status
      assert_equal :tenant_context_mismatch, resolution.reason
      assert_nil resolution.policy
    end
  end

  # -- Tenant context mismatch: could not determine, never "determined no" ---

  test "resolve under a mismatched tenant context is indeterminate even when the requested tenant has a policy in force" do
    with_tenant(TENANT) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

    with_tenant(OTHER_TENANT) do
      resolution = resolve(TENANT)
      assert_equal :indeterminate, resolution.status
      assert_equal :tenant_context_mismatch, resolution.reason
      assert_nil resolution.policy
      refute resolution.resolved?
      assert_nil resolution.version_reference
    end
  end

  test "resolve under a mismatched tenant context is indeterminate when the requested tenant has no policy" do
    with_tenant(OTHER_TENANT) do
      resolution = resolve(TENANT)
      assert_equal :indeterminate, resolution.status
      assert_equal :tenant_context_mismatch, resolution.reason
      assert_nil resolution.policy
    end
  end

  test "resolve checks the tenant context before the as_of, so a past as_of under a mismatch is indeterminate too" do
    with_tenant(TENANT) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

    with_tenant(OTHER_TENANT) do
      resolution = resolve_at(database_now - 1.hour)
      assert_equal :indeterminate, resolution.status
      assert_equal :tenant_context_mismatch, resolution.reason
      assert_nil resolution.policy
    end
  end

  test "resolve with no tenant context raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::AlternateResourcePolicy.resolve(tenant_identifier: TENANT, date_of_service: DOS, as_of: database_now)
    end
  end

  # -- Resolution reason -----------------------------------------------------

  test "Resolution takes status and policy and has a nil reason by default" do
    resolution = Corvid::AlternateResourcePolicy::Resolution.new(status: :none_in_force, policy: nil)
    assert_nil resolution.reason
    assert_equal :none_in_force, resolution.status
  end

  test "reason is nil on resolved, none_in_force, ambiguous and not_recorded; indeterminate names why" do
    with_tenant(TENANT) do
      assert_nil resolve(TENANT).reason, "none_in_force"

      policy = create_policy!(policy_key: "federal_baseline", effective_on: Date.new(2025, 1, 1))
      resolved = resolve(TENANT)
      assert_equal :resolved, resolved.status
      assert_nil resolved.reason, "resolved"

      future = resolve_at(database_now + 1.hour)
      assert_equal :indeterminate, future.status
      assert_equal :as_of_not_before_database_clock, future.reason, "indeterminate for a future as_of"

      create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 1, 1))
      ambiguous = resolve(TENANT)
      assert_equal :ambiguous, ambiguous.status
      assert_nil ambiguous.reason, "ambiguous"

      not_recorded = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: policy.policy_key, version: 99
      )
      assert_equal :not_recorded, not_recorded.status
      assert_nil not_recorded.reason, "not_recorded"

      replayed = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: policy.policy_key, version: policy.version
      )
      assert_equal :resolved, replayed.status
      assert_nil replayed.reason, "at_version resolved"
    end
  end

  test "another tenant's policy does not make this tenant's resolution ambiguous" do
    mine = with_tenant(TENANT) { create_policy!(effective_on: Date.new(2025, 1, 1)) }
    with_tenant(OTHER_TENANT) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

    resolution = with_tenant(TENANT) { resolve(TENANT) }
    assert_equal :resolved, resolution.status
    assert_equal mine, resolution.policy
    assert_equal TENANT, resolution.policy.tenant_identifier
  end

  # -- resolve: argument checks ----------------------------------------------

  test "resolve raises ArgumentError on a blank tenant_identifier" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        assert_raises(ArgumentError) do
          Corvid::AlternateResourcePolicy.resolve(
            tenant_identifier: blank, date_of_service: DOS, as_of: Time.current
          )
        end
      end
    end
  end

  test "resolve raises ArgumentError when date_of_service is not exactly a Date" do
    with_tenant(TENANT) do
      [ nil, "2025-06-15", DateTime.new(2025, 6, 15), Time.zone.parse(NOW) ].each do |bad|
        assert_raises(ArgumentError, "date_of_service #{bad.inspect}") do
          Corvid::AlternateResourcePolicy.resolve(
            tenant_identifier: TENANT, date_of_service: bad, as_of: Time.current
          )
        end
      end
    end
  end

  test "resolve raises ArgumentError when as_of is not a Time" do
    with_tenant(TENANT) do
      [ nil, DOS, "2025-06-15 12:00:00" ].each do |bad|
        assert_raises(ArgumentError, "as_of #{bad.inspect}") do
          Corvid::AlternateResourcePolicy.resolve(
            tenant_identifier: TENANT, date_of_service: DOS, as_of: bad
          )
        end
      end
    end
  end

  # The app clock read on the same host, after the policy is recorded and
  # before the query, is a placeable as_of (owner decision 4).
  test "resolve accepts a plain Time and a TimeWithZone for as_of from the app clock" do
    with_tenant(TENANT) do
      create_policy!(effective_on: Date.new(2025, 1, 1))
      [ Time.now, Time.current ].each do |as_of|
        resolution = Corvid::AlternateResourcePolicy.resolve(
          tenant_identifier: TENANT, date_of_service: DOS, as_of: as_of
        )
        assert_equal :resolved, resolution.status, "as_of #{as_of.inspect}"
      end
    end
  end

  # -- resolve: an as_of that cannot be placed -------------------------------
  #
  # Owner decision 4: an as_of at or after the database's current time may
  # still gain rows recorded at or before it, so it is indeterminate, never
  # a policy match.

  test "resolve is indeterminate for an as_of after the database clock even with one policy in force" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert_equal policy, resolve_at(database_now).policy, "precondition: the policy is in force now"

      [ 1.minute, 1.day, 5.years ].each do |ahead|
        resolution = resolve_at(database_now + ahead)
        assert_equal :indeterminate, resolution.status, "as_of database_now + #{ahead.inspect}"
        assert_nil resolution.policy
        refute resolution.resolved?
      end
    end
  end

  test "resolve with as_of at or after the database clock read at resolve is indeterminate with reason as_of_not_before_database_clock" do
    with_tenant(TENANT) do
      create_policy!(effective_on: Date.new(2025, 1, 1))

      fixed_clock = Time.utc(2025, 6, 15, 12, 0, 0)
      klass = Corvid::AlternateResourcePolicy.singleton_class
      original_clock = Corvid::AlternateResourcePolicy.method(:database_clock)
      klass.define_method(:database_clock) { fixed_clock }
      begin
        resolution = resolve_at(fixed_clock)
        assert_equal :indeterminate, resolution.status
        assert_equal :as_of_not_before_database_clock, resolution.reason
        assert_nil resolution.policy

        later = resolve_at(fixed_clock + 1.second)
        assert_equal :indeterminate, later.status
        assert_equal :as_of_not_before_database_clock, later.reason
        assert_nil later.policy
      ensure
        klass.define_method(:database_clock, original_clock)
      end
    end
  end

  test "resolve is indeterminate for a future as_of whatever is in force" do
    with_tenant(TENANT) do
      assert_equal :indeterminate, resolve_at(database_now + 1.hour).status, "no policy recorded"

      create_policy!(policy_key: "federal_baseline", effective_on: Date.new(2025, 1, 1))
      create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 1, 1))
      assert_equal :ambiguous, resolve_at(database_now).status, "precondition: two in force now"
      assert_equal :indeterminate, resolve_at(database_now + 1.hour).status, "two policies recorded"
    end
  end

  test "an app clock moved ahead by travel_to gives an indeterminate as_of" do
    with_tenant(TENANT) do
      create_policy!(effective_on: Date.new(2025, 1, 1))

      resolution = travel_to(FAR_FUTURE) do
        Corvid::AlternateResourcePolicy.resolve(tenant_identifier: TENANT, date_of_service: DOS, as_of: Time.current)
      end
      assert_equal :indeterminate, resolution.status
      assert_nil resolution.policy
      refute resolution.resolved?
    end
  end

  # -- Replay: a past as_of decides the same way later -----------------------
  #
  # A decision for a past as_of uses only what was recorded by then. The
  # policies are arranged as recorded two hours ago (a historical fixture);
  # the retirement is recorded now, by the database clock.

  test "replay: two policies ambiguous as of an earlier time stay ambiguous after a backdated retirement" do
    with_tenant(TENANT) do
      recorded = database_now - 2.hours
      retired = create_policy!(policy_key: "federal_baseline", effective_on: Date.new(2025, 1, 1))
      kept = create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 1, 1))
      [ retired, kept ].each { |policy| backdate_policy_recording!(policy, to: recorded) }
      query_as_of = recorded + 1.hour

      before = resolve_at(query_as_of)
      assert_equal :ambiguous, before.status
      assert_nil before.policy

      retired.update!(expires_on: BACKDATED_EXPIRY)
      retired_at = retired.reload.expires_on_recorded_at
      assert_operator retired_at, :>, query_as_of

      after = resolve_at(query_as_of)
      assert_equal :ambiguous, after.status, "a decision as of #{query_as_of} must not use an expiry recorded later"
      assert_nil after.policy

      later = resolve_at(database_now)
      assert_equal :resolved, later.status
      assert_equal kept, later.policy
    end
  end

  test "replay: a single policy retired later with a backdated expiry stays resolved for an earlier as_of" do
    with_tenant(TENANT) do
      recorded = database_now - 2.hours
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      backdate_policy_recording!(policy, to: recorded)
      policy.update!(expires_on: BACKDATED_EXPIRY)
      retired_at = policy.reload.expires_on_recorded_at

      earlier = resolve_at(recorded + 1.hour)
      assert_equal :resolved, earlier.status
      assert_equal policy, earlier.policy

      [ retired_at, database_now ].each do |as_of|
        resolution = resolve_at(as_of)
        assert_equal :none_in_force, resolution.status, "as_of #{as_of}"
        assert_nil resolution.policy
      end
    end
  end

  test "an expiry recorded exactly at as_of is honoured and one recorded a second later is not" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      backdate_policy_recording!(policy, to: database_now - 1.hour)
      policy.update!(expires_on: BACKDATED_EXPIRY)
      retired_at = policy.reload.expires_on_recorded_at
      assert_recorded_now retired_at, "expires_on_recorded_at"

      at_record = resolve_at(retired_at)
      assert_equal :none_in_force, at_record.status
      assert_nil at_record.policy

      just_before = resolve_at(retired_at - 1.second)
      assert_equal :resolved, just_before.status
      assert_equal policy, just_before.policy
    end
  end

  test "a policy created already expired is ignored from its creation on" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: DOS - 1)
      policy.reload
      assert_equal policy.created_at, policy.expires_on_recorded_at

      [ policy.created_at, database_now ].each do |as_of|
        resolution = resolve_at(as_of)
        assert_equal :none_in_force, resolution.status, "as_of #{as_of}"
        assert_nil resolution.policy
      end
    end
  end

  test "replay: a policy created later with a backdated created_at does not make an earlier as_of ambiguous" do
    with_tenant(TENANT) do
      first = create_policy!(policy_key: "federal_baseline", effective_on: Date.new(2025, 1, 1))
      backdate_policy_recording!(first, to: database_now - 1.hour)
      query_as_of = first.created_at + 1.minute

      before = resolve_at(query_as_of)
      assert_equal :resolved, before.status
      assert_equal first, before.policy

      create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 1, 1),
        created_at: first.created_at - 1.day)

      after = resolve_at(query_as_of)
      assert_equal :resolved, after.status, "a decision as of #{query_as_of} must not use a policy recorded later"
      assert_equal first, after.policy

      later = resolve_at(database_now)
      assert_equal :ambiguous, later.status
      assert_nil later.policy
    end
  end

  test "a lone policy created with a backdated created_at is not in force for an earlier as_of" do
    with_tenant(TENANT) do
      claimed = database_now - 1.day
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), created_at: claimed)
      recorded = policy.reload.created_at

      [ claimed + 1.hour, recorded - 1.second ].each do |as_of|
        earlier = resolve_at(as_of)
        assert_equal :none_in_force, earlier.status, "as_of #{as_of}"
        assert_nil earlier.policy
      end

      at_creation = resolve_at(recorded)
      assert_equal :resolved, at_creation.status
      assert_equal policy, at_creation.policy
    end
  end

  test "a backdated created_at on create with expires_on does not backdate expires_on_recorded_at" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: BACKDATED_EXPIRY,
        created_at: database_now - 1.day)
      policy.reload
      assert_recorded_now policy.created_at, "created_at"
      assert_equal policy.created_at, policy.expires_on_recorded_at
    end
  end

  # -- Recorded version: replay answers from the version a decision used ---
  #
  # A decision records the exact policy version it used (version_reference)
  # and replay answers from that recorded version with at_version. It never
  # re-resolves, so a policy recorded later cannot change a decision already
  # made.

  test "version_reference of a resolved resolution names the tenant, key and version" do
    with_tenant(TENANT) do
      policy = create_policy!(policy_key: "federal_baseline", version: 3)

      resolution = resolve(TENANT)
      assert_equal :resolved, resolution.status
      reference = resolution.version_reference
      assert_instance_of Corvid::AlternateResourcePolicy::VersionReference, reference
      assert_equal TENANT, reference.tenant_identifier
      assert_equal "federal_baseline", reference.policy_key
      assert_equal 3, reference.version
      assert_equal policy.tenant_identifier, reference.tenant_identifier
    end
  end

  test "version_reference is nil when nothing is in force" do
    with_tenant(TENANT) do
      resolution = resolve(TENANT)
      assert_equal :none_in_force, resolution.status
      assert_nil resolution.version_reference
    end
  end

  test "version_reference is nil when the resolution is ambiguous" do
    with_tenant(TENANT) do
      create_policy!(policy_key: "federal_baseline")
      create_policy!(policy_key: "site_baseline")

      resolution = resolve(TENANT)
      assert_equal :ambiguous, resolution.status
      assert_nil resolution.version_reference
    end
  end

  test "version_reference is nil when the resolution is indeterminate" do
    with_tenant(TENANT) do
      create_policy!

      resolution = resolve_at(database_now + 1.hour)
      assert_equal :indeterminate, resolution.status
      assert_nil resolution.version_reference
    end
  end

  test "at_version returns the recorded policy as resolved" do
    with_tenant(TENANT) do
      policy = create_policy!(policy_key: "federal_baseline", version: 2)

      replayed = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: "federal_baseline", version: 2
      )
      assert_equal :resolved, replayed.status
      assert_equal policy, replayed.policy
    end
  end

  test "at_version round-trips the version_reference of a decision" do
    with_tenant(TENANT) do
      policy = create_policy!(version: 4)
      reference = resolve(TENANT).version_reference
      refute_nil reference

      replayed = Corvid::AlternateResourcePolicy.at_version(**reference.to_h)
      assert_equal :resolved, replayed.status
      assert_equal policy, replayed.policy
      assert_equal reference, replayed.version_reference
    end
  end

  test "at_version still returns the recorded policy after a later backdated policy makes resolve ambiguous" do
    with_tenant(TENANT) do
      first = create_policy!(policy_key: "federal_baseline", effective_on: Date.new(2025, 1, 1))
      backdate_policy_recording!(first, to: database_now - 1.hour)
      query_as_of = first.created_at + 1.minute

      decision = resolve_at(query_as_of)
      assert_equal :resolved, decision.status
      reference = decision.version_reference
      refute_nil reference

      create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 1, 1),
        created_at: first.created_at - 1.day)

      assert_equal :ambiguous, resolve_at(database_now).status

      replayed = Corvid::AlternateResourcePolicy.at_version(**reference.to_h)
      assert_equal :resolved, replayed.status
      assert_equal first, replayed.policy
    end
  end

  test "at_version still returns the recorded policy after it is retired and resolve no longer finds it" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      backdate_policy_recording!(policy, to: database_now - 2.hours)
      reference = resolve_at(policy.created_at + 1.hour).version_reference
      refute_nil reference

      policy.update!(expires_on: BACKDATED_EXPIRY)
      assert_equal :none_in_force, resolve_at(database_now).status

      replayed = Corvid::AlternateResourcePolicy.at_version(**reference.to_h)
      assert_equal :resolved, replayed.status
      assert_equal policy, replayed.policy
    end
  end

  test "at_version returns the recorded version whatever its effective_on or expires_on" do
    with_tenant(TENANT) do
      future = create_policy!(policy_key: "future_policy", effective_on: Date.new(2099, 1, 1))
      expired = create_policy!(policy_key: "expired_policy", effective_on: Date.new(2020, 1, 1),
        expires_on: Date.new(2020, 12, 31))

      [ future, expired ].each do |policy|
        replayed = Corvid::AlternateResourcePolicy.at_version(
          tenant_identifier: TENANT, policy_key: policy.policy_key, version: policy.version
        )
        assert_equal :resolved, replayed.status, policy.policy_key
        assert_equal policy, replayed.policy
      end
    end
  end

  test "at_version does not re-resolve to what is in force now" do
    with_tenant(TENANT) do
      old = create_policy!(policy_key: "federal_baseline", version: 1, effective_on: Date.new(2025, 1, 1))
      current = create_policy!(policy_key: "federal_baseline", version: 2, effective_on: Date.new(2025, 1, 1))

      replayed = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: "federal_baseline", version: 1
      )
      assert_equal :resolved, replayed.status
      assert_equal old, replayed.policy
      refute_equal current, replayed.policy
    end
  end

  test "at_version with a version that has no row is not_recorded with no policy" do
    with_tenant(TENANT) do
      create_policy!(policy_key: "federal_baseline", version: 1)

      replayed = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: "federal_baseline", version: 2
      )
      assert_equal :not_recorded, replayed.status
      assert_nil replayed.policy
      assert_nil replayed.version_reference
    end
  end

  test "at_version with a key that has no row is not_recorded with no policy" do
    with_tenant(TENANT) do
      create_policy!(policy_key: "federal_baseline", version: 1)

      replayed = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: "site_baseline", version: 1
      )
      assert_equal :not_recorded, replayed.status
      assert_nil replayed.policy
    end
  end

  test "at_version with a tenant that has no row is not_recorded with no policy" do
    with_tenant(TENANT) do
      create_policy!(policy_key: "federal_baseline", version: 1)
    end

    with_tenant("tnt_arp_unknown") do
      replayed = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: "tnt_arp_unknown", policy_key: "federal_baseline", version: 1
      )
      assert_equal :not_recorded, replayed.status
      assert_nil replayed.reason
      assert_nil replayed.policy
    end
  end

  test "at_version does not substitute v1 for v2 or v2 for v1" do
    with_tenant(TENANT) do
      only_v1 = create_policy!(policy_key: "federal_baseline", version: 1)
      only_v2 = create_policy!(policy_key: "site_baseline", version: 2)

      wanted_v2 = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: "federal_baseline", version: 2
      )
      assert_equal :not_recorded, wanted_v2.status
      assert_nil wanted_v2.policy

      wanted_v1 = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: "site_baseline", version: 1
      )
      assert_equal :not_recorded, wanted_v1.status
      assert_nil wanted_v1.policy

      assert_equal only_v1, Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: "federal_baseline", version: 1
      ).policy
      assert_equal only_v2, Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: "site_baseline", version: 2
      ).policy
    end
  end

  test "at_version does not return another tenant's row with the same key and version" do
    other = with_tenant(OTHER_TENANT) { create_policy!(policy_key: "federal_baseline", version: 1) }
    assert_equal OTHER_TENANT, other.tenant_identifier

    with_tenant(TENANT) do
      replayed = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: TENANT, policy_key: "federal_baseline", version: 1
      )
      assert_equal :not_recorded, replayed.status
      assert_nil replayed.policy
    end

    with_tenant(TENANT) do
      create_policy!(policy_key: "federal_baseline", version: 1)

      replayed = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: OTHER_TENANT, policy_key: "federal_baseline", version: 1
      )
      assert_equal :indeterminate, replayed.status, "a mismatch is could-not-determine, never not_recorded"
      assert_equal :tenant_context_mismatch, replayed.reason
      assert_nil replayed.policy
    end
  end

  test "at_version under a mismatched tenant context is indeterminate even when the requested tenant has the row" do
    other = with_tenant(OTHER_TENANT) { create_policy!(policy_key: "federal_baseline", version: 1) }

    with_tenant(TENANT) do
      replayed = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: other.tenant_identifier, policy_key: "federal_baseline", version: 1
      )
      assert_equal :indeterminate, replayed.status
      assert_equal :tenant_context_mismatch, replayed.reason
      assert_nil replayed.policy
      assert_nil replayed.version_reference
      refute replayed.resolved?
    end
  end

  test "at_version under a mismatched tenant context is indeterminate when the requested tenant has no row" do
    with_tenant(TENANT) do
      replayed = Corvid::AlternateResourcePolicy.at_version(
        tenant_identifier: OTHER_TENANT, policy_key: "federal_baseline", version: 1
      )
      assert_equal :indeterminate, replayed.status
      assert_equal :tenant_context_mismatch, replayed.reason
      assert_nil replayed.policy
      assert_nil replayed.version_reference
    end
  end

  test "at_version under a mismatched tenant context is never not_recorded or resolved" do
    with_tenant(OTHER_TENANT) { create_policy!(policy_key: "federal_baseline", version: 1) }

    with_tenant(TENANT) do
      [ [ "federal_baseline", 1 ], [ "federal_baseline", 2 ], [ "site_baseline", 1 ] ].each do |key, version|
        replayed = Corvid::AlternateResourcePolicy.at_version(
          tenant_identifier: OTHER_TENANT, policy_key: key, version: version
        )
        refute_includes %i[not_recorded resolved], replayed.status, "#{key} v#{version}"
        assert_equal :tenant_context_mismatch, replayed.reason, "#{key} v#{version}"
      end
    end
  end

  test "an unscoped block does not bypass the tenant context check in at_version" do
    with_tenant(OTHER_TENANT) { create_policy!(policy_key: "federal_baseline", version: 1) }

    with_tenant(TENANT) do
      replayed = Corvid::AlternateResourcePolicy.unscoped do
        Corvid::AlternateResourcePolicy.at_version(
          tenant_identifier: OTHER_TENANT, policy_key: "federal_baseline", version: 1
        )
      end
      assert_equal :indeterminate, replayed.status
      assert_equal :tenant_context_mismatch, replayed.reason
      assert_nil replayed.policy
    end
  end

  test "at_version with no tenant context raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::AlternateResourcePolicy.at_version(tenant_identifier: TENANT, policy_key: "federal_baseline", version: 1)
    end
  end

  # #1146 makes recorded policies immutable. Until then at_version is exact
  # only to the extent that the row recorded under a tenant, key and version
  # has not been changed or removed.
  test "at_version stays exact because a recorded policy cannot be changed or removed" do
    skip "#1146: recorded policies become immutable; until then at_version returns whatever row is recorded under that tenant, key and version"

    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      ref = resolve(TENANT).version_reference
      refute_nil ref

      assert_raises(Corvid::AlternateResourcePolicy::ImmutablePolicyError) do
        policy.update!(effective_on: Date.new(2030, 1, 1))
      end
      assert_raises(Corvid::AlternateResourcePolicy::ImmutablePolicyError) { policy.destroy! }

      replayed = Corvid::AlternateResourcePolicy.at_version(**ref.to_h)
      assert_equal :resolved, replayed.status
      assert_equal policy.id, replayed.policy.id
      assert_equal Date.new(2025, 1, 1), replayed.policy.effective_on
    end
  end

  test "at_version rejects a tenant_identifier that is not a non-blank String" do
    [ nil, "", "   ", :tnt_arp_alpha, 1 ].each do |bad|
      assert_raises(ArgumentError, "tenant_identifier #{bad.inspect}") do
        Corvid::AlternateResourcePolicy.at_version(tenant_identifier: bad, policy_key: "federal_baseline", version: 1)
      end
    end
  end

  test "at_version rejects a policy_key that is not a non-blank String" do
    [ nil, "", "   ", :federal_baseline, 1 ].each do |bad|
      assert_raises(ArgumentError, "policy_key #{bad.inspect}") do
        Corvid::AlternateResourcePolicy.at_version(tenant_identifier: TENANT, policy_key: bad, version: 1)
      end
    end
  end

  test "at_version rejects a version that is not an Integer greater than zero" do
    [ 0, -1, nil, "1", 1.0 ].each do |bad|
      assert_raises(ArgumentError, "version #{bad.inspect}") do
        Corvid::AlternateResourcePolicy.at_version(tenant_identifier: TENANT, policy_key: "federal_baseline", version: bad)
      end
    end
  end

  private

  # Resolves as of the database clock read now: after every policy recorded
  # so far, and before the clock at resolve.
  def resolve(tenant)
    Corvid::AlternateResourcePolicy.resolve(
      tenant_identifier: tenant, date_of_service: DOS, as_of: database_now
    )
  end

  def build_policy(**overrides)
    Corvid::AlternateResourcePolicy.new({
      policy_key: "federal_baseline",
      version: 1,
      rule_type: "payer_of_last_resort",
      effective_on: Date.new(2025, 1, 1),
      expires_on: nil
    }.merge(overrides))
  end

  def create_policy!(**overrides)
    policy = build_policy(**overrides)
    policy.save!
    policy
  end

  # A row a CHECK test inserts directly. Where the row carries expires_on
  # and the caller does not say otherwise, expires_on_recorded_at is set to
  # created_at, so each CHECK test is rejected only for the reason it names.
  def row(**overrides)
    attrs = {
      tenant_identifier: TENANT,
      policy_key: "federal_baseline",
      version: 1,
      rule_type: "payer_of_last_resort",
      effective_on: Date.new(2025, 1, 1),
      expires_on: nil,
      created_at: Time.current,
      updated_at: Time.current
    }.merge(overrides)
    return attrs if overrides.key?(:expires_on_recorded_at)

    with_expiry_recorded(attrs, at: attrs[:created_at])
  end

  # Adds expires_on_recorded_at to attrs that set expires_on.
  def with_expiry_recorded(attrs, at: Time.current)
    return attrs if attrs[:expires_on].nil?

    attrs.merge(expires_on_recorded_at: at)
  end

  def resolve_at(as_of)
    Corvid::AlternateResourcePolicy.resolve(tenant_identifier: TENANT, date_of_service: DOS, as_of: as_of)
  end

  def assert_insert_rejected(attrs)
    assert_raises(ActiveRecord::StatementInvalid, "expected the database to reject #{attrs.inspect}") do
      Corvid::AlternateResourcePolicy.transaction(requires_new: true) do
        Corvid::AlternateResourcePolicy.unscoped.insert_all!([ attrs ])
      end
    end
  end

  # A CHECK is the database's guard, so it is exercised with a class-level
  # update_all that bypasses the model.
  def assert_db_rejects(record, attrs)
    error = assert_raises(ActiveRecord::StatementInvalid) do
      record.class.transaction(requires_new: true) do
        record.class.unscoped.where(id: record.id).update_all(attrs)
      end
    end
    message = error.cause&.message || error.message
    assert message.match?(/check constraint|violates/i), "expected CHECK violation, got: #{message}"
  end

  # A recorded moment taken from the database clock: within a few seconds
  # of the database's current time.
  def assert_recorded_now(moment, label)
    refute_nil moment, "#{label} must be recorded"
    now = database_now
    assert_in_delta now.to_f, moment.to_f, CLOCK_TOLERANCE.to_f,
      "#{label} #{moment.inspect} must come from the database clock (now #{now.inspect})"
  end

  def assert_refuses_expiry_mutation!(policy)
    frozen_expires, frozen_recorded = Corvid::AlternateResourcePolicy.where(id: policy.id)
      .pick(:expires_on, :expires_on_recorded_at)
    assert_raises(Corvid::AlternateResourcePolicy::ImmutablePolicyError) { yield }
    policy.reload
    assert_equal frozen_expires, policy.expires_on
    assert_equal frozen_recorded, policy.expires_on_recorded_at
  end
end
