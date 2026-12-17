# frozen_string_literal: true

require "test_helper"

# Issue #328, first slice: per-tenant, versioned alternate-resource policy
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

  test "database rejects update_columns that break a CHECK" do
    with_tenant(TENANT) do
      policy = create_policy!
      assert_db_rejects(policy, rule_type: "site_tightened")
      assert_db_rejects(policy, version: 0)
      assert_db_rejects(policy, with_expiry_recorded({ expires_on: policy.effective_on - 1 }))
    end
  end

  # -- Immutability ----------------------------------------------------------

  test "a persisted policy may set expires_on once from nil" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert policy.update(expires_on: Date.new(2025, 12, 31)), policy.errors.full_messages.inspect
      assert_equal Date.new(2025, 12, 31), policy.reload.expires_on
    end
  end

  test "a persisted policy cannot change an already set expires_on" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 12, 31))

      refute policy.update(expires_on: Date.new(2026, 12, 31))
      policy.reload
      refute policy.update(expires_on: nil)
      assert_equal Date.new(2025, 12, 31), policy.reload.expires_on
    end
  end

  test "expires_on set once is then frozen" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert policy.update(expires_on: Date.new(2025, 12, 31))

      refute policy.update(expires_on: Date.new(2025, 7, 1))
      assert_equal Date.new(2025, 12, 31), policy.reload.expires_on
    end
  end

  test "a persisted policy cannot change rule_type" do
    with_tenant(TENANT) do
      policy = create_policy!
      refute policy.update(rule_type: "payer_of_last_resort_v2")
      assert_equal "payer_of_last_resort", policy.reload.rule_type
    end
  end

  test "a persisted policy cannot change effective_on" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      refute policy.update(effective_on: Date.new(2024, 1, 1))
      assert_equal Date.new(2025, 1, 1), policy.reload.effective_on
    end
  end

  test "a persisted policy cannot change version" do
    with_tenant(TENANT) do
      policy = create_policy!(version: 1)
      refute policy.update(version: 2)
      assert_equal 1, policy.reload.version
    end
  end

  test "a persisted policy cannot change policy_key" do
    with_tenant(TENANT) do
      policy = create_policy!(policy_key: "federal_baseline")
      refute policy.update(policy_key: "federal_baseline_renamed")
      assert_equal "federal_baseline", policy.reload.policy_key
    end
  end

  test "a persisted policy cannot change tenant_identifier" do
    with_tenant(TENANT) do
      policy = create_policy!
      refute policy.update(tenant_identifier: OTHER_TENANT)
      assert_equal TENANT, policy.reload.tenant_identifier
    end
  end

  # -- resolve: in force -----------------------------------------------------

  test "resolve returns the one policy in force" do
    travel_to Time.zone.parse(NOW) do
      policy = with_tenant(TENANT) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

      resolution = with_tenant(TENANT) { resolve(TENANT) }
      assert_equal :resolved, resolution.status
      assert_equal policy, resolution.policy
    end
  end

  test "resolve includes a policy taking effect on the date of service" do
    travel_to Time.zone.parse(NOW) do
      starts = with_tenant(TENANT) { create_policy!(policy_key: "starts_today", effective_on: DOS) }
      with_tenant(TENANT) do
        resolution = resolve(TENANT)
        assert_equal :resolved, resolution.status
        assert_equal starts, resolution.policy
      end
    end
  end

  test "resolve includes a policy expiring on the date of service" do
    travel_to Time.zone.parse(NOW) do
      ends = with_tenant(TENANT) do
        create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: DOS)
      end
      with_tenant(TENANT) do
        resolution = resolve(TENANT)
        assert_equal :resolved, resolution.status
        assert_equal ends, resolution.policy
      end
    end
  end

  # -- resolve: absence never verifies ---------------------------------------

  test "resolve with no policy at all is none_in_force" do
    travel_to Time.zone.parse(NOW) do
      resolution = with_tenant(TENANT) { resolve(TENANT) }
      assert_equal :none_in_force, resolution.status
      assert_nil resolution.policy
    end
  end

  test "resolve ignores an expired policy" do
    travel_to Time.zone.parse(NOW) do
      with_tenant(TENANT) do
        create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: DOS - 1)
        resolution = resolve(TENANT)
        assert_equal :none_in_force, resolution.status
        assert_nil resolution.policy
      end
    end
  end

  test "resolve ignores a policy that takes effect after the date of service" do
    travel_to Time.zone.parse(NOW) do
      with_tenant(TENANT) do
        create_policy!(effective_on: DOS + 1)
        resolution = resolve(TENANT)
        assert_equal :none_in_force, resolution.status
        assert_nil resolution.policy
      end
    end
  end

  test "resolve ignores a policy recorded after as_of" do
    with_tenant(TENANT) do
      travel_to(Time.zone.parse(NOW)) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

      resolution = Corvid::AlternateResourcePolicy.resolve(
        tenant_identifier: TENANT,
        date_of_service: DOS,
        as_of: Time.zone.parse(NOW) - 1.second
      )
      assert_equal :none_in_force, resolution.status
      assert_nil resolution.policy

      at_creation = Corvid::AlternateResourcePolicy.resolve(
        tenant_identifier: TENANT, date_of_service: DOS, as_of: Time.zone.parse(NOW)
      )
      assert_equal :resolved, at_creation.status
    end
  end

  test "resolve with two policies of different keys in force is ambiguous" do
    travel_to Time.zone.parse(NOW) do
      with_tenant(TENANT) do
        create_policy!(policy_key: "federal_baseline", effective_on: Date.new(2025, 1, 1))
        create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 3, 1))

        resolution = resolve(TENANT)
        assert_equal :ambiguous, resolution.status
        assert_nil resolution.policy
      end
    end
  end

  test "resolve with two versions of one key both in force is ambiguous" do
    travel_to Time.zone.parse(NOW) do
      with_tenant(TENANT) do
        create_policy!(version: 1, effective_on: Date.new(2025, 1, 1))
        create_policy!(version: 2, effective_on: Date.new(2025, 3, 1))

        resolution = resolve(TENANT)
        assert_equal :ambiguous, resolution.status
        assert_nil resolution.policy
      end
    end
  end

  test "resolve with a superseded version expired is resolved to the newer version" do
    travel_to Time.zone.parse(NOW) do
      with_tenant(TENANT) do
        create_policy!(version: 1, effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 2, 28))
        v2 = create_policy!(version: 2, effective_on: Date.new(2025, 3, 1))

        resolution = resolve(TENANT)
        assert_equal :resolved, resolution.status
        assert_equal v2, resolution.policy
      end
    end
  end

  # -- resolve: tenant isolation ---------------------------------------------

  test "resolve never returns another tenant's policy" do
    travel_to Time.zone.parse(NOW) do
      with_tenant(OTHER_TENANT) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

      resolution = with_tenant(TENANT) { resolve(TENANT) }
      assert_equal :none_in_force, resolution.status
      assert_nil resolution.policy
    end
  end

  test "resolve never returns another tenant's policy even with that tenant's context set" do
    travel_to Time.zone.parse(NOW) do
      with_tenant(OTHER_TENANT) do
        create_policy!(effective_on: Date.new(2025, 1, 1))

        resolution = resolve(TENANT)
        assert_equal :none_in_force, resolution.status
        assert_nil resolution.policy
      end
    end
  end

  test "another tenant's policy does not make this tenant's resolution ambiguous" do
    travel_to Time.zone.parse(NOW) do
      mine = with_tenant(TENANT) { create_policy!(effective_on: Date.new(2025, 1, 1)) }
      with_tenant(OTHER_TENANT) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

      resolution = with_tenant(TENANT) { resolve(TENANT) }
      assert_equal :resolved, resolution.status
      assert_equal mine, resolution.policy
      assert_equal TENANT, resolution.policy.tenant_identifier
    end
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

  test "resolve accepts a plain Time and a TimeWithZone for as_of" do
    travel_to Time.zone.parse(NOW) do
      with_tenant(TENANT) do
        create_policy!(effective_on: Date.new(2025, 1, 1))
        [ Time.now, Time.current ].each do |as_of|
          resolution = Corvid::AlternateResourcePolicy.resolve(
            tenant_identifier: TENANT, date_of_service: DOS, as_of: as_of
          )
          assert_equal :resolved, resolution.status
        end
      end
    end
  end

  # -- Round 1 gate findings -------------------------------------------------

  test "a persisted policy cannot change created_at" do
    with_tenant(TENANT) do
      policy = travel_to(Time.zone.parse(NOW)) { create_policy!(effective_on: Date.new(2025, 1, 1)) }
      recorded = policy.reload.created_at

      refute policy.update(created_at: recorded + 1.year), "update of created_at must be invalid"
      assert policy.errors[:created_at].any?
      assert_equal recorded, policy.reload.created_at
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

  # -- Expiry recorded-at (review thread) ------------------------------------
  #
  # A decision for a past as_of must use only what was recorded by that
  # as_of. created_at says when a policy was recorded; expires_on_recorded_at
  # says when its expires_on was recorded, which may be later.

  RECORDED = Time.utc(2025, 6, 14, 10, 0, 0)
  QUERY_AS_OF = Time.utc(2025, 6, 15, 12, 0, 0)
  RETIRED_AT = Time.utc(2025, 6, 20, 12, 0, 0)
  BACKDATED_EXPIRY = Date.new(2025, 6, 14)

  test "the policies table has a nullable datetime expires_on_recorded_at column" do
    Corvid::AlternateResourcePolicy.reset_column_information
    column = Corvid::AlternateResourcePolicy.columns_hash["expires_on_recorded_at"]
    refute_nil column, "corvid_alternate_resource_policies must have an expires_on_recorded_at column"
    assert_equal :datetime, column.type
    assert column.null, "expires_on_recorded_at must be nullable"
  end

  test "creating a policy with expires_on records expires_on_recorded_at at created_at" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) do
        create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 12, 31))
      end
      policy.reload
      refute_nil policy.expires_on_recorded_at
      assert_equal policy.created_at, policy.expires_on_recorded_at
    end
  end

  test "creating a policy without expires_on leaves expires_on_recorded_at nil" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) { create_policy!(effective_on: Date.new(2025, 1, 1)) }
      assert_nil policy.reload.expires_on_recorded_at
    end
  end

  test "setting expires_on from nil records expires_on_recorded_at at the time of the update" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

      travel_to(RETIRED_AT) do
        assert policy.update(expires_on: BACKDATED_EXPIRY), policy.errors.full_messages.inspect
        assert_equal Time.current, policy.reload.expires_on_recorded_at
      end
      assert_equal RETIRED_AT, policy.reload.expires_on_recorded_at
      refute_equal policy.created_at, policy.expires_on_recorded_at
    end
  end

  test "a caller-supplied expires_on_recorded_at on create is ignored" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) do
        create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 12, 31),
          expires_on_recorded_at: RECORDED - 1.year)
      end
      policy.reload
      assert_equal policy.created_at, policy.expires_on_recorded_at
    end
  end

  test "a caller-supplied expires_on_recorded_at on create without expires_on is ignored" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) do
        build_policy(effective_on: Date.new(2025, 1, 1), expires_on_recorded_at: RECORDED - 1.year)
      end
      saved = travel_to(RECORDED) { policy.save }
      assert saved, policy.errors.full_messages.inspect
      assert policy.persisted?
      assert_nil Corvid::AlternateResourcePolicy.where(id: policy.id).pick(:expires_on_recorded_at)
    end
  end

  test "a caller-supplied expires_on_recorded_at on the update that sets expires_on is overwritten" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

      travel_to(RETIRED_AT) do
        assert policy.update(expires_on: BACKDATED_EXPIRY, expires_on_recorded_at: RETIRED_AT - 1.year),
          policy.errors.full_messages.inspect
      end
      policy.reload
      assert_equal BACKDATED_EXPIRY, policy.expires_on
      assert_equal RETIRED_AT, policy.expires_on_recorded_at
    end
  end

  test "expires_on_recorded_at cannot change once set" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) { create_policy!(effective_on: Date.new(2025, 1, 1)) }
      travel_to(RETIRED_AT) { assert policy.update(expires_on: BACKDATED_EXPIRY) }
      recorded = policy.reload.expires_on_recorded_at
      refute_nil recorded

      [ recorded - 1.year, recorded + 1.year, nil ].each do |bad|
        policy.reload
        refute policy.update(expires_on_recorded_at: bad),
          "update of expires_on_recorded_at to #{bad.inspect} must be invalid"
        assert policy.errors[:expires_on_recorded_at].any?
        assert_equal recorded, policy.reload.expires_on_recorded_at
      end
    end
  end

  test "an update setting only expires_on_recorded_at while expires_on stays nil is invalid" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

      travel_to(RETIRED_AT) do
        refute policy.update(expires_on_recorded_at: Time.current),
          "expires_on_recorded_at without expires_on must be invalid"
        assert policy.errors[:expires_on_recorded_at].any?
      end
      policy.reload
      assert_nil policy.expires_on
      assert_nil policy.expires_on_recorded_at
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

  test "replay: two policies ambiguous as of an earlier time stay ambiguous after a backdated retirement" do
    with_tenant(TENANT) do
      retired, kept = travel_to(RECORDED) do
        [
          create_policy!(policy_key: "federal_baseline", effective_on: Date.new(2025, 1, 1)),
          create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 1, 1))
        ]
      end

      before = resolve_at(QUERY_AS_OF)
      assert_equal :ambiguous, before.status
      assert_nil before.policy

      travel_to(RETIRED_AT) { retired.update!(expires_on: BACKDATED_EXPIRY) }

      after = resolve_at(QUERY_AS_OF)
      assert_equal :ambiguous, after.status, "a decision as of #{QUERY_AS_OF} must not use an expiry recorded later"
      assert_nil after.policy

      later = resolve_at(RETIRED_AT + 1.hour)
      assert_equal :resolved, later.status
      assert_equal kept, later.policy
    end
  end

  test "replay: a single policy retired later with a backdated expiry stays resolved for an earlier as_of" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) { create_policy!(effective_on: Date.new(2025, 1, 1)) }
      travel_to(RETIRED_AT) { policy.update!(expires_on: BACKDATED_EXPIRY) }

      earlier = resolve_at(QUERY_AS_OF)
      assert_equal :resolved, earlier.status
      assert_equal policy, earlier.policy

      [ RETIRED_AT, RETIRED_AT + 1.day ].each do |as_of|
        resolution = resolve_at(as_of)
        assert_equal :none_in_force, resolution.status, "as_of #{as_of}"
        assert_nil resolution.policy
      end
    end
  end

  test "an expiry recorded exactly at as_of is honoured and one recorded a second later is not" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) { create_policy!(effective_on: Date.new(2025, 1, 1)) }
      travel_to(RETIRED_AT) { policy.update!(expires_on: BACKDATED_EXPIRY) }
      assert_equal RETIRED_AT, policy.reload.expires_on_recorded_at

      at_record = resolve_at(RETIRED_AT)
      assert_equal :none_in_force, at_record.status
      assert_nil at_record.policy

      just_before = resolve_at(RETIRED_AT - 1.second)
      assert_equal :resolved, just_before.status
      assert_equal policy, just_before.policy
    end
  end

  test "a policy created already expired is ignored from its creation on" do
    with_tenant(TENANT) do
      policy = travel_to(Time.zone.parse(NOW)) do
        create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: DOS - 1)
      end
      policy.reload
      assert_equal policy.created_at, policy.expires_on_recorded_at

      [ policy.created_at, policy.created_at + 1.day ].each do |as_of|
        resolution = resolve_at(as_of)
        assert_equal :none_in_force, resolution.status, "as_of #{as_of}"
        assert_nil resolution.policy
      end
    end
  end

  # -- Round 2 gate findings -------------------------------------------------
  #
  # created_at is the moment a policy was recorded, so on create it is the
  # clock at save and a caller value is ignored; otherwise a later write
  # could change a decision for an earlier as_of.

  CREATED_LATER = RECORDED + 5.days
  BACKDATED_CREATED_AT = RECORDED - 1.day

  test "a caller-supplied created_at on create is ignored and the clock at save is stored" do
    with_tenant(TENANT) do
      policy = travel_to(CREATED_LATER) do
        create_policy!(effective_on: Date.new(2025, 1, 1), created_at: BACKDATED_CREATED_AT,
          updated_at: BACKDATED_CREATED_AT)
      end
      policy.reload
      assert_equal CREATED_LATER, policy.created_at
      assert_equal CREATED_LATER, policy.updated_at
    end
  end

  test "replay: a policy created later with a backdated created_at does not make an earlier as_of ambiguous" do
    with_tenant(TENANT) do
      first = travel_to(RECORDED) { create_policy!(policy_key: "federal_baseline", effective_on: Date.new(2025, 1, 1)) }

      before = resolve_at(RECORDED)
      assert_equal :resolved, before.status
      assert_equal first, before.policy

      travel_to(CREATED_LATER) do
        create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 1, 1),
          created_at: BACKDATED_CREATED_AT)
      end

      after = resolve_at(RECORDED)
      assert_equal :resolved, after.status, "a decision as of #{RECORDED} must not use a policy recorded later"
      assert_equal first, after.policy

      later = resolve_at(CREATED_LATER)
      assert_equal :ambiguous, later.status
      assert_nil later.policy
    end
  end

  test "a lone policy created later with a backdated created_at is not in force for an earlier as_of" do
    with_tenant(TENANT) do
      policy = travel_to(CREATED_LATER) do
        create_policy!(effective_on: Date.new(2025, 1, 1), created_at: BACKDATED_CREATED_AT)
      end

      earlier = resolve_at(QUERY_AS_OF)
      assert_equal :none_in_force, earlier.status
      assert_nil earlier.policy

      at_creation = resolve_at(CREATED_LATER)
      assert_equal :resolved, at_creation.status
      assert_equal policy, at_creation.policy
    end
  end

  test "a backdated created_at on create with expires_on does not backdate expires_on_recorded_at" do
    with_tenant(TENANT) do
      policy = travel_to(CREATED_LATER) do
        create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: BACKDATED_EXPIRY,
          created_at: BACKDATED_CREATED_AT)
      end
      policy.reload
      assert_equal CREATED_LATER, policy.created_at
      assert_equal CREATED_LATER, policy.expires_on_recorded_at
    end
  end

  test "save without validation cannot rewrite expires_on_recorded_at on a retired policy" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) { create_policy!(effective_on: Date.new(2025, 1, 1)) }
      travel_to(RETIRED_AT) { policy.update!(expires_on: BACKDATED_EXPIRY) }
      policy.reload
      assert_equal RETIRED_AT, policy.expires_on_recorded_at
      assert_equal :resolved, resolve_at(QUERY_AS_OF).status

      policy.expires_on_recorded_at = policy.created_at
      Corvid::AlternateResourcePolicy.transaction(requires_new: true) do
        travel_to(RETIRED_AT + 1.day) { policy.save(validate: false) }
      end

      assert_equal RETIRED_AT, Corvid::AlternateResourcePolicy.where(id: policy.id).pick(:expires_on_recorded_at)
      assert_equal RETIRED_AT, policy.reload.expires_on_recorded_at
      earlier = resolve_at(QUERY_AS_OF)
      assert_equal :resolved, earlier.status, "a decision as of #{QUERY_AS_OF} must not change"
      assert_equal policy, earlier.policy
    end
  end

  test "save without validation cannot set expires_on_recorded_at while expires_on stays nil" do
    with_tenant(TENANT) do
      policy = travel_to(RECORDED) { create_policy!(effective_on: Date.new(2025, 1, 1)) }

      policy.expires_on_recorded_at = RETIRED_AT
      assert_nothing_raised do
        Corvid::AlternateResourcePolicy.transaction(requires_new: true) do
          travel_to(RETIRED_AT) { policy.save(validate: false) }
        end
      end

      policy.reload
      assert_nil policy.expires_on
      assert_nil policy.expires_on_recorded_at
    end
  end

  private

  def resolve(tenant)
    Corvid::AlternateResourcePolicy.resolve(
      tenant_identifier: tenant, date_of_service: DOS, as_of: Time.current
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

  def assert_db_rejects(record, attrs)
    error = assert_raises(ActiveRecord::StatementInvalid) do
      record.class.transaction(requires_new: true) do
        record.update_columns(attrs)
      end
    end
    message = error.cause&.message || error.message
    assert message.match?(/check constraint|violates/i), "expected CHECK violation, got: #{message}"
  end
end
