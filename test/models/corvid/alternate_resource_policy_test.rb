# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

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

  # -- Immutability: frozen attributes raise ---------------------------------
  #
  # Owner decision 1: on a persisted policy any change to a frozen attribute
  # raises ImmutablePolicyError, on every write path, and leaves the row as
  # it was. The one allowed change is expires_on from nil to a date through
  # save or update, which records expires_on_recorded_at.

  RECORDED = Time.utc(2025, 6, 14, 10, 0, 0)
  RETIREMENT = Date.new(2025, 12, 31)
  BACKDATED_EXPIRY = Date.new(2025, 6, 14)

  # [label, attribute, new value given the persisted policy]
  FROZEN_CHANGES = [
    [ "tenant_identifier", "tenant_identifier", ->(_p) { OTHER_TENANT } ],
    [ "policy_key", "policy_key", ->(_p) { "federal_baseline_renamed" } ],
    [ "version", "version", ->(p) { p.version + 1 } ],
    [ "rule_type", "rule_type", ->(_p) { "payer_of_last_resort_v2" } ],
    [ "effective_on", "effective_on", ->(p) { p.effective_on - 1.year } ],
    [ "created_at", "created_at", ->(p) { p.created_at - 1.year } ],
    [ "expires_on_recorded_at", "expires_on_recorded_at", ->(p) { p.expires_on_recorded_at + 1.year } ],
    [ "expires_on date -> other date", "expires_on", ->(p) { p.expires_on + 1.year } ],
    [ "expires_on date -> nil", "expires_on", ->(_p) { nil } ]
  ].freeze

  WRITERS = {
    "save" => ->(p, attribute, value) { p[attribute] = value; p.save },
    "save!" => ->(p, attribute, value) { p[attribute] = value; p.save! },
    "save(validate: false)" => ->(p, attribute, value) { p[attribute] = value; p.save(validate: false) },
    "update" => ->(p, attribute, value) { p.update(attribute => value) },
    "update!" => ->(p, attribute, value) { p.update!(attribute => value) },
    "update_attribute" => ->(p, attribute, value) { p.update_attribute(attribute, value) },
    "update_column" => ->(p, attribute, value) { p.update_column(attribute, value) },
    "update_columns" => ->(p, attribute, value) { p.update_columns(attribute => value) }
  }.freeze

  test "ImmutablePolicyError is an ActiveRecord::ActiveRecordError" do
    assert_operator Corvid::AlternateResourcePolicy::ImmutablePolicyError, :<, ActiveRecord::ActiveRecordError
  end

  test "every write path raises ImmutablePolicyError on a frozen attribute and leaves the row unchanged" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT)
      refute_nil policy.reload.expires_on_recorded_at

      failures = []
      FROZEN_CHANGES.each do |label, attribute, value_for|
        WRITERS.each do |path, write|
          failures.concat(refusal_failures(policy, "#{path} #{label}") do |fresh|
            write.call(fresh, attribute, value_for.call(fresh))
          end)
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "touch with a frozen attribute name raises ImmutablePolicyError and leaves the row unchanged" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT)
      past = policy.reload.created_at - 1.year

      touches = {
        "touch(:created_at)" => ->(p) { p.touch(:created_at) },
        "touch(:expires_on_recorded_at)" => ->(p) { p.touch(:expires_on_recorded_at) },
        "touch(:effective_on)" => ->(p) { p.touch(:effective_on) },
        "touch(:expires_on)" => ->(p) { p.touch(:expires_on) },
        "touch(:created_at, time: past)" => ->(p) { p.touch(:created_at, time: past) },
        "touch(:expires_on_recorded_at, time: past)" => ->(p) { p.touch(:expires_on_recorded_at, time: past) },
        "touch(:effective_on, time: past)" => ->(p) { p.touch(:effective_on, time: past) }
      }

      failures = touches.flat_map { |name, touch| refusal_failures(policy, name, &touch) }
      assert_empty failures, failures.join("\n")
    end
  end

  test "expires_on cannot be set from nil except through save or update" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert_nil policy.reload.expires_on

      paths = {
        "update_column(:expires_on)" => ->(p) { p.update_column(:expires_on, RETIREMENT) },
        "update_columns(expires_on:)" => ->(p) { p.update_columns(expires_on: RETIREMENT) },
        "update_columns(expires_on:, expires_on_recorded_at:)" => ->(p) {
          p.update_columns(expires_on: RETIREMENT, expires_on_recorded_at: p.created_at)
        },
        "touch(:expires_on)" => ->(p) { p.touch(:expires_on) },
        "touch(:expires_on_recorded_at)" => ->(p) { p.touch(:expires_on_recorded_at) }
      }

      failures = paths.flat_map { |name, write| refusal_failures(policy, name, &write) }
      assert_empty failures, failures.join("\n")
    end
  end

  # Without an enclosing savepoint: a write path must refuse before it
  # writes, not write and then raise. Values here satisfy every CHECK, so
  # only the model can stop them.
  test "column writers and touch refuse before writing, with no transaction to roll them back" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT)
      policy.reload

      attempts = {
        "update_column(:policy_key)" => ->(p) { p.update_column(:policy_key, "federal_baseline_renamed") },
        "update_columns(created_at:)" => ->(p) { p.update_columns(created_at: p.created_at - 1.year) },
        "update_columns(expires_on_recorded_at:)" => ->(p) {
          p.update_columns(expires_on_recorded_at: p.expires_on_recorded_at + 1.year)
        },
        "update_column(:expires_on)" => ->(p) { p.update_column(:expires_on, RETIREMENT + 1) },
        "touch(:expires_on_recorded_at)" => ->(p) { p.touch(:expires_on_recorded_at) },
        "touch(:expires_on)" => ->(p) { p.touch(:expires_on) }
      }

      failures = []
      attempts.each do |name, write|
        before = stored_row(policy)
        error = capture_error { write.call(Corvid::AlternateResourcePolicy.unscoped.find(policy.id)) }
        failures << "#{name}: expected ImmutablePolicyError, got #{error&.class || 'no error'}" unless immutable?(error)
        failures << "#{name}: the row changed" unless stored_row(policy) == before
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "a persisted policy cannot change an already set expires_on" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT)

      assert_refused(policy) { policy.update(expires_on: Date.new(2026, 12, 31)) }
      policy.reload
      assert_refused(policy) { policy.update(expires_on: nil) }
      assert_equal RETIREMENT, policy.reload.expires_on
    end
  end

  test "expires_on set once is then frozen" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert policy.update(expires_on: RETIREMENT)

      assert_refused(policy) { policy.update(expires_on: Date.new(2025, 7, 1)) }
      assert_equal RETIREMENT, policy.reload.expires_on
    end
  end

  test "a persisted policy cannot change rule_type" do
    with_tenant(TENANT) do
      policy = create_policy!
      assert_refused(policy) { policy.update(rule_type: "payer_of_last_resort_v2") }
      assert_equal "payer_of_last_resort", policy.reload.rule_type
    end
  end

  test "a persisted policy cannot change effective_on" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert_refused(policy) { policy.update(effective_on: Date.new(2024, 1, 1)) }
      assert_equal Date.new(2025, 1, 1), policy.reload.effective_on
    end
  end

  test "a persisted policy cannot change version" do
    with_tenant(TENANT) do
      policy = create_policy!(version: 1)
      assert_refused(policy) { policy.update(version: 2) }
      assert_equal 1, policy.reload.version
    end
  end

  test "a persisted policy cannot change policy_key" do
    with_tenant(TENANT) do
      policy = create_policy!(policy_key: "federal_baseline")
      assert_refused(policy) { policy.update(policy_key: "federal_baseline_renamed") }
      assert_equal "federal_baseline", policy.reload.policy_key
    end
  end

  test "a persisted policy cannot change tenant_identifier" do
    with_tenant(TENANT) do
      policy = create_policy!
      assert_refused(policy) { policy.update(tenant_identifier: OTHER_TENANT) }
      assert_equal TENANT, policy.reload.tenant_identifier
    end
  end

  test "a persisted policy cannot change created_at" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      recorded = policy.reload.created_at

      assert_refused(policy) { policy.update(created_at: recorded + 1.year) }
      assert_refused(policy) { policy.update(created_at: recorded - 1.year) }
      assert_equal recorded, policy.reload.created_at
    end
  end

  # -- Immutability: what stays allowed --------------------------------------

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

  test "a plain touch is allowed and changes no frozen attribute" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT)
      frozen = %w[tenant_identifier policy_key version rule_type effective_on created_at expires_on expires_on_recorded_at]
      before = stored_row(policy).slice(*frozen)

      assert_nothing_raised { Corvid::AlternateResourcePolicy.find(policy.id).touch }
      assert_equal before, stored_row(policy).slice(*frozen)
    end
  end

  # -- Immutability: touch_later ---------------------------------------------
  #
  # Owner ruling (corvid#328): touch_later writes the named columns into the
  # instance at once and to the row when the enclosing transaction commits,
  # through a touch that names no column, so the touch guard never sees
  # them. Reproduced: AlternateResourcePolicy.transaction { policy.touch_later(:effective_on) }
  # raised nothing and moved effective_on to today. touch_later naming an
  # IMMUTABLE_ATTRIBUTES column or lock_version, as a symbol, a string or an
  # alias, must raise ImmutablePolicyError before anything changes; a plain
  # touch_later (updated_at only) stays allowed.
  #
  # Each attempt runs in a transaction of its own, not a savepoint, so a
  # deferred touch reaches the row at commit if it is not refused; each
  # attempt therefore gets a policy of its own.

  test "touch_later naming any immutable column raises ImmutablePolicyError and changes nothing" do
    with_tenant(TENANT) do
      failures = []
      [ nil, RETIREMENT ].each do |expires_on|
        state = expires_on.nil? ? "unretired" : "retired"
        Corvid::AlternateResourcePolicy::IMMUTABLE_ATTRIBUTES.each do |column|
          { "symbol" => column.to_sym, "string" => column }.each do |form, name|
            policy = create_policy!(policy_key: touch_later_key, effective_on: Date.new(2025, 1, 1), expires_on: expires_on)
            failures.concat(touch_later_failures(policy, "#{state} touch_later(#{name.inspect}) (#{form})") do |fresh|
              fresh.touch_later(name)
            end)
          end
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "touch_later naming lock_version raises ImmutablePolicyError and changes nothing" do
    with_tenant(TENANT) do
      failures = []
      [ nil, RETIREMENT ].each do |expires_on|
        state = expires_on.nil? ? "unretired" : "retired"
        { "symbol" => :lock_version, "string" => "lock_version" }.each do |form, name|
          policy = create_policy!(policy_key: touch_later_key, effective_on: Date.new(2025, 1, 1), expires_on: expires_on)
          failures.concat(touch_later_failures(policy, "#{state} touch_later(#{name.inspect}) (#{form})") do |fresh|
            fresh.touch_later(name)
          end)
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # Outside the retirement path: an unretired policy's expiry columns are
  # set only by save or update, never by a deferred touch.
  test "touch_later naming expires_on or expires_on_recorded_at on an unretired policy raises and changes nothing" do
    with_tenant(TENANT) do
      failures = []
      %w[expires_on expires_on_recorded_at].each do |column|
        [ column.to_sym, column ].each do |name|
          policy = create_policy!(policy_key: touch_later_key, effective_on: Date.new(2025, 1, 1))
          assert_nil policy.reload.expires_on, "precondition"
          failures.concat(touch_later_failures(policy, "touch_later(#{name.inspect})") { |fresh| fresh.touch_later(name) })
          failures << "touch_later(#{name.inspect}): expires_on was set" unless policy.reload.expires_on.nil?
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "touch_later naming updated_at together with an immutable column raises and changes nothing" do
    with_tenant(TENANT) do
      attempts = {
        "touch_later(:updated_at, :effective_on)" => ->(p) { p.touch_later(:updated_at, :effective_on) },
        "touch_later(\"updated_at\", \"created_at\")" => ->(p) { p.touch_later("updated_at", "created_at") },
        "touch_later twice, then an immutable column" => ->(p) { p.touch_later; p.touch_later(:effective_on) }
      }

      failures = attempts.flat_map do |name, write|
        policy = create_policy!(policy_key: touch_later_key, effective_on: Date.new(2025, 1, 1))
        touch_later_failures(policy, name, &write)
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # An alias resolves to its column, as Rails' own touch_later resolves it,
  # so an alias of an immutable column is refused like the column. The
  # model declares no such alias today, so one is stubbed in for the call.
  test "touch_later naming an alias of an immutable column raises and changes nothing" do
    with_tenant(TENANT) do
      aliases = Corvid::AlternateResourcePolicy.attribute_aliases.merge(
        "starts_on" => "effective_on", "recorded_on" => "created_at", "lock_counter" => "lock_version"
      )

      failures = []
      %w[starts_on recorded_on lock_counter].each do |alias_name|
        [ alias_name.to_sym, alias_name ].each do |name|
          policy = create_policy!(policy_key: touch_later_key, effective_on: Date.new(2025, 1, 1))
          failures.concat(touch_later_failures(policy, "touch_later(#{name.inspect}) (alias)") do |fresh|
            Corvid::AlternateResourcePolicy.stub(:attribute_aliases, aliases) { fresh.touch_later(name) }
          end)
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "a plain touch_later (updated_at only) on a persisted policy stays allowed and changes no immutable column" do
    with_tenant(TENANT) do
      failures = []
      [ nil, RETIREMENT ].each do |expires_on|
        state = expires_on.nil? ? "unretired" : "retired"
        policy = create_policy!(policy_key: touch_later_key, effective_on: Date.new(2025, 1, 1), expires_on: expires_on)
        before = stored_row(policy).slice(*Corvid::AlternateResourcePolicy::IMMUTABLE_ATTRIBUTES)
        error = capture_error do
          Corvid::AlternateResourcePolicy.transaction do
            Corvid::AlternateResourcePolicy.unscoped.find(policy.id).touch_later
          end
        end
        failures << "#{state} touch_later: raised #{error.class}" unless error.nil?
        unless stored_row(policy).slice(*Corvid::AlternateResourcePolicy::IMMUTABLE_ATTRIBUTES) == before
          failures << "#{state} touch_later: an immutable column changed"
        end
      end
      assert_empty failures, failures.join("\n")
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

  # -- Immutability: update_columns with touch: ------------------------------
  #
  # Owner decision (#1082 review): Rails 8.1 update_columns removes a
  # "touch" key from its attributes and merges the named timestamps into
  # the write, so a guard that reads only the attribute keys lets
  # touch: [:created_at] rewrite a recorded moment. Naming an immutable
  # column through touch: is refused like naming it as an attribute.

  test "update_columns with touch: naming created_at raises ImmutablePolicyError and leaves the row unchanged" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      past = policy.reload.created_at - 1.year

      attempts = {
        "touch: :created_at" => ->(p) { p.update_columns(updated_at: Time.current, touch: :created_at) },
        "touch: \"created_at\"" => ->(p) { p.update_columns(updated_at: Time.current, touch: "created_at") },
        "touch: [:created_at]" => ->(p) { p.update_columns(updated_at: Time.current, touch: [ :created_at ]) },
        "touch: [\"created_at\"]" => ->(p) { p.update_columns(updated_at: Time.current, touch: [ "created_at" ]) },
        "touch: [:created_at, { time: past }]" => ->(p) {
          p.update_columns(updated_at: Time.current, touch: [ :created_at, { time: past } ])
        },
        "touch: [:updated_at, :created_at]" => ->(p) { p.update_columns(touch: [ :updated_at, :created_at ]) },
        "string keys \"touch\" => [:created_at]" => ->(p) {
          p.update_columns("updated_at" => Time.current, "touch" => [ :created_at ])
        },
        "string keys \"touch\" => [:created_at, { time: past }]" => ->(p) {
          p.update_columns("updated_at" => Time.current, "touch" => [ :created_at, { time: past } ])
        }
      }

      failures = attempts.flat_map { |name, write| refusal_failures(policy, name, &write) }
      assert_empty failures, failures.join("\n")
    end
  end

  test "update_column with touch: naming created_at raises ImmutablePolicyError and leaves the row unchanged" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      past = policy.reload.created_at - 1.year

      attempts = {
        "update_column(:updated_at, t, touch: [:created_at])" => ->(p) {
          p.update_column(:updated_at, Time.current, touch: [ :created_at ])
        },
        "update_column(:updated_at, t, touch: :created_at)" => ->(p) {
          p.update_column(:updated_at, Time.current, touch: :created_at)
        },
        "update_column(:updated_at, t, touch: [:created_at, { time: past }])" => ->(p) {
          p.update_column(:updated_at, Time.current, touch: [ :created_at, { time: past } ])
        }
      }

      failures = attempts.flat_map { |name, write| refusal_failures(policy, name, &write) }
      assert_empty failures, failures.join("\n")
    end
  end

  test "update_columns with touch: naming a retirement column of a retired policy raises and leaves the row unchanged" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT)
      refute_nil policy.reload.expires_on_recorded_at
      later = policy.expires_on_recorded_at + 1.year

      attempts = {
        "touch: :expires_on_recorded_at" => ->(p) {
          p.update_columns(updated_at: Time.current, touch: :expires_on_recorded_at)
        },
        "touch: [:expires_on_recorded_at, { time: later }]" => ->(p) {
          p.update_columns(updated_at: Time.current, touch: [ :expires_on_recorded_at, { time: later } ])
        },
        "touch: [:expires_on]" => ->(p) { p.update_columns(updated_at: Time.current, touch: [ :expires_on ]) },
        "touch: [:expires_on, { time: later }]" => ->(p) {
          p.update_columns(updated_at: Time.current, touch: [ :expires_on, { time: later } ])
        },
        "update_column(:updated_at, t, touch: :expires_on_recorded_at)" => ->(p) {
          p.update_column(:updated_at, Time.current, touch: :expires_on_recorded_at)
        }
      }

      failures = attempts.flat_map { |name, write| refusal_failures(policy, name, &write) }
      assert_empty failures, failures.join("\n")
    end
  end

  test "update_columns with touch: true on updated_at only stays allowed and changes no frozen column" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT)
      frozen = Corvid::AlternateResourcePolicy::IMMUTABLE_ATTRIBUTES
      before = stored_row(policy).slice(*frozen)
      stamp = policy.reload.updated_at + 1.hour

      assert_nothing_raised do
        Corvid::AlternateResourcePolicy.find(policy.id).update_columns(updated_at: stamp, touch: true)
      end
      assert_equal before, stored_row(policy).slice(*frozen)
    end
  end

  # -- Immutability: lock_version is not a caller's to write -----------------
  #
  # Owner decision (#1082 review): a recorded policy's frozen attributes, an
  # expiry already set, and the recorded moments never change through any
  # instance write path. A stale writer that assigns the current
  # lock_version gets past optimistic locking, and because its own
  # expires_on_in_database is still nil the guard reads its write as a
  # retirement. Writing lock_version directly is therefore refused.

  STALE_WRITERS = {
    "update!" => ->(b, date) { b.update!(expires_on: date) },
    "update" => ->(b, date) { b.update(expires_on: date) },
    "save(validate: false)" => ->(b, date) { b.expires_on = date; b.save(validate: false) },
    "save!" => ->(b, date) { b.expires_on = date; b.save! },
    "update_attribute" => ->(b, date) { b.update_attribute(:expires_on, date) }
  }.freeze

  test "a stale writer that assigns the current lock_version cannot overwrite a set expiry" do
    with_tenant(TENANT) do
      first = Date.new(2025, 12, 31)
      second = Date.new(2025, 6, 30)

      failures = []
      STALE_WRITERS.each do |name, write|
        Corvid::AlternateResourcePolicy.transaction(requires_new: true) do
          policy = create_policy!(effective_on: Date.new(2025, 1, 1))
          a = Corvid::AlternateResourcePolicy.find(policy.id)
          b = Corvid::AlternateResourcePolicy.find(policy.id)
          assert_nil b.expires_on

          a.update!(expires_on: first)
          before = stored_row(policy)
          assert_equal first, before["expires_on"]
          refute_nil before["expires_on_recorded_at"]

          b.lock_version = a.lock_version
          error = capture_error do
            Corvid::AlternateResourcePolicy.transaction(requires_new: true) { write.call(b, second) }
          end
          after = stored_row(policy)

          # update may answer false instead of raising; the row is what counts.
          if name != "update" || error
            unless error.is_a?(Corvid::AlternateResourcePolicy::ImmutablePolicyError) ||
                error.is_a?(ActiveRecord::StaleObjectError)
              failures << "#{name}: expected ImmutablePolicyError or StaleObjectError, got #{error&.class || 'no error'}"
            end
          end
          failures << "#{name}: stored expires_on became #{after['expires_on']}" unless after["expires_on"] == first
          unless after["expires_on_recorded_at"] == before["expires_on_recorded_at"]
            failures << "#{name}: expires_on_recorded_at changed"
          end
          failures << "#{name}: the row changed" unless after == before
          raise ActiveRecord::Rollback
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  test "the reproduced stale update! with an assigned lock_version raises and keeps the first expiry" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      a = Corvid::AlternateResourcePolicy.find(policy.id)
      b = Corvid::AlternateResourcePolicy.find(policy.id)

      a.update!(expires_on: Date.new(2025, 12, 31))
      recorded = stored_row(policy)["expires_on_recorded_at"]

      b.lock_version = a.lock_version
      assert_raises(Corvid::AlternateResourcePolicy::ImmutablePolicyError, ActiveRecord::StaleObjectError) do
        Corvid::AlternateResourcePolicy.transaction(requires_new: true) do
          b.update!(expires_on: Date.new(2025, 6, 30))
        end
      end
      stored = Corvid::AlternateResourcePolicy.unscoped.find(policy.id)
      assert_equal Date.new(2025, 12, 31), stored.expires_on
      assert_equal recorded, stored.expires_on_recorded_at
    end
  end

  test "assigning lock_version on a persisted policy and saving raises ImmutablePolicyError" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      policy.reload

      attempts = {
        "lock_version += 1, save" => ->(p) { p.lock_version += 1; p.save },
        "lock_version += 1, save!" => ->(p) { p.lock_version += 1; p.save! },
        "lock_version += 1, save(validate: false)" => ->(p) { p.lock_version += 1; p.save(validate: false) },
        "lock_version = 0 after a touch, save" => ->(p) {
          p.touch
          p.lock_version = 0
          p.save
        },
        "update(lock_version:)" => ->(p) { p.update(lock_version: p.lock_version + 1) },
        "update!(lock_version:)" => ->(p) { p.update!(lock_version: p.lock_version + 1) },
        "update_attribute(:lock_version)" => ->(p) { p.update_attribute(:lock_version, p.lock_version + 1) },
        "lock_version += 1 with a retirement, update" => ->(p) {
          p.lock_version += 1
          p.update(expires_on: RETIREMENT)
        }
      }

      failures = attempts.flat_map { |name, write| refusal_failures(policy, name, &write) }
      assert_empty failures, failures.join("\n")
    end
  end

  test "update_columns, update_column and increment! on lock_version raise ImmutablePolicyError" do
    with_tenant(TENANT) do
      unretired = create_policy!(policy_key: "federal_baseline", effective_on: Date.new(2025, 1, 1))
      retired = create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 1, 1), expires_on: RETIREMENT)

      attempts = {
        "update_columns(lock_version: n)" => ->(p) { p.update_columns(lock_version: p.lock_version + 7) },
        "update_columns(\"lock_version\" => n)" => ->(p) { p.update_columns("lock_version" => p.lock_version + 7) },
        "update_column(:lock_version, n)" => ->(p) { p.update_column(:lock_version, p.lock_version + 7) },
        "increment!(:lock_version)" => ->(p) { p.increment!(:lock_version) },
        "decrement!(:lock_version)" => ->(p) { p.decrement!(:lock_version) }
      }

      failures = []
      [ unretired, retired ].each do |policy|
        label = policy.expires_on.nil? ? "unretired" : "retired"
        attempts.each do |name, write|
          failures.concat(refusal_failures(policy, "#{label} #{name}", &write))
        end
      end
      assert_empty failures, failures.join("\n")
    end
  end

  # -- Destroy is refused ----------------------------------------------------
  #
  # Owner decision 2: a recorded policy is never removed through the model.
  # Class-level delete_all stays available (test cleanup uses it).

  test "destroy, destroy! and delete raise ImmutablePolicyError and the row stays" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))

      removals = {
        "destroy" => ->(p) { p.destroy },
        "destroy!" => ->(p) { p.destroy! },
        "delete" => ->(p) { p.delete }
      }
      failures = removals.flat_map { |name, remove| refusal_failures(policy, name, &remove) }
      assert_empty failures, failures.join("\n")
      assert Corvid::AlternateResourcePolicy.unscoped.exists?(policy.id)
    end
  end

  test "class-level delete_all still removes policies" do
    with_tenant(TENANT) do
      create_policy!(policy_key: "federal_baseline")
      create_policy!(policy_key: "site_baseline")
    end

    Corvid::AlternateResourcePolicy.unscoped.delete_all
    assert_equal 0, Corvid::AlternateResourcePolicy.unscoped.count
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

  test "expires_on_recorded_at cannot change once set" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      assert policy.update(expires_on: BACKDATED_EXPIRY)
      recorded = policy.reload.expires_on_recorded_at
      refute_nil recorded

      [ recorded - 1.year, recorded + 1.year, nil ].each do |bad|
        policy.reload
        assert_refused(policy, "update of expires_on_recorded_at to #{bad.inspect}") do
          policy.update(expires_on_recorded_at: bad)
        end
        assert_equal recorded, policy.reload.expires_on_recorded_at
      end
    end
  end

  test "an update setting only expires_on_recorded_at while expires_on stays nil raises" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))

      assert_refused(policy) { policy.update(expires_on_recorded_at: database_now) }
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
      assert_equal :none_in_force, resolution.status
      assert_nil resolution.policy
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

  test "save without validation cannot rewrite expires_on_recorded_at on a retired policy" do
    with_tenant(TENANT) do
      recorded = database_now - 2.hours
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))
      backdate_policy_recording!(policy, to: recorded)
      policy.update!(expires_on: BACKDATED_EXPIRY)
      policy.reload
      retired_at = policy.expires_on_recorded_at
      query_as_of = recorded + 1.hour
      assert_equal :resolved, resolve_at(query_as_of).status

      policy.expires_on_recorded_at = policy.created_at
      assert_refused(policy) { policy.save(validate: false) }

      assert_equal retired_at, Corvid::AlternateResourcePolicy.where(id: policy.id).pick(:expires_on_recorded_at)
      earlier = resolve_at(query_as_of)
      assert_equal :resolved, earlier.status, "a decision as of #{query_as_of} must not change"
      assert_equal policy, earlier.policy
    end
  end

  test "save without validation cannot set expires_on_recorded_at while expires_on stays nil" do
    with_tenant(TENANT) do
      policy = create_policy!(effective_on: Date.new(2025, 1, 1))

      policy.expires_on_recorded_at = database_now
      assert_refused(policy) { policy.save(validate: false) }

      policy.reload
      assert_nil policy.expires_on
      assert_nil policy.expires_on_recorded_at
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

  # The stored row's attributes, or nil once the row is gone.
  def stored_row(policy)
    Corvid::AlternateResourcePolicy.unscoped.find_by(id: policy.id)&.attributes
  end

  def immutable?(error)
    error.is_a?(Corvid::AlternateResourcePolicy::ImmutablePolicyError)
  end

  def capture_error
    yield
    nil
  rescue StandardError => e
    e
  end

  # Asserts the block raises ImmutablePolicyError and leaves the stored row
  # exactly as it was. The block runs in a savepoint so that a write the
  # database refuses does not abort the test transaction.
  def assert_refused(policy, message = nil, &block)
    before = stored_row(policy)
    expected = [ Corvid::AlternateResourcePolicy::ImmutablePolicyError, message ].compact
    assert_raises(*expected) do
      Corvid::AlternateResourcePolicy.transaction(requires_new: true, &block)
    end
    assert_equal before, stored_row(policy), "the row must be unchanged #{message}".strip
  end

  # Runs one refused write on a fresh instance of policy and returns the
  # ways it fell short (empty when it raised ImmutablePolicyError and the
  # row is unchanged). Every attempt is rolled back afterwards, so attempts
  # never leak into each other.
  def refusal_failures(policy, name)
    failures = []
    Corvid::AlternateResourcePolicy.transaction(requires_new: true) do
      before = stored_row(policy)
      error = capture_error do
        Corvid::AlternateResourcePolicy.transaction(requires_new: true) do
          yield Corvid::AlternateResourcePolicy.unscoped.find(policy.id)
        end
      end
      failures << "#{name}: expected ImmutablePolicyError, got #{error&.class || 'no error'}" unless immutable?(error)
      failures << "#{name}: the row changed" unless stored_row(policy) == before
      raise ActiveRecord::Rollback
    end
    failures
  end

  # A policy_key of its own for each touch_later attempt (see the
  # touch_later section: an attempt that is not refused commits).
  def touch_later_key
    @touch_later_keys = (@touch_later_keys || 0) + 1
    "touch_later_#{@touch_later_keys}"
  end

  # Runs one touch_later attempt on a fresh instance of policy inside a
  # transaction of its own (not a savepoint), so a deferred touch that is
  # not refused reaches the row at commit. Returns the ways it fell short
  # (empty when it raised ImmutablePolicyError and neither the stored row
  # nor the instance's immutable attributes and lock_version changed).
  def touch_later_failures(policy, name)
    guarded = Corvid::AlternateResourcePolicy::IMMUTABLE_ATTRIBUTES + %w[lock_version]
    failures = []
    before = stored_row(policy)
    fresh = Corvid::AlternateResourcePolicy.unscoped.find(policy.id)
    in_memory = fresh.attributes.slice(*guarded)
    error = capture_error do
      Corvid::AlternateResourcePolicy.transaction { yield fresh }
    end
    failures << "#{name}: expected ImmutablePolicyError, got #{error&.class || 'no error'}" unless immutable?(error)
    after = stored_row(policy)
    unless after == before
      changed = before.keys.reject { |key| before[key] == after&.[](key) }
      failures << "#{name}: the row changed (#{changed.join(', ')})"
    end
    unless fresh.attributes.slice(*guarded) == in_memory
      failures << "#{name}: the instance's immutable attributes changed"
    end
    failures
  end

  # A recorded moment taken from the database clock: within a few seconds
  # of the database's current time.
  def assert_recorded_now(moment, label)
    refute_nil moment, "#{label} must be recorded"
    now = database_now
    assert_in_delta now.to_f, moment.to_f, CLOCK_TOLERANCE.to_f,
      "#{label} #{moment.inspect} must come from the database clock (now #{now.inspect})"
  end
end
