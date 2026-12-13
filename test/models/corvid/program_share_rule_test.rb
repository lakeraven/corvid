# frozen_string_literal: true

require "test_helper"

# Issue #183: the configured, dated share rule that replaces the hard-coded
# 50/50 default. Synthetic data only.
class Corvid::ProgramShareRuleTest < ActiveSupport::TestCase
  TENANT = "tnt_example"
  OTHER_TENANT = "tnt_other_example"
  PROGRAM = "state_aid_example"

  setup do
    # Not in clean_corvid_tables!; a database-level test below may leave rows
    # behind if a constraint is ever missing.
    Corvid::ProgramShareRule.unscoped.delete_all
  end

  teardown do
    Corvid::ProgramShareRule.unscoped.delete_all if Corvid.const_defined?(:ProgramShareRule)
  end

  test "a complete rule is valid and saves" do
    with_tenant(TENANT) do
      rule = build_rule
      assert rule.valid?, rule.errors.full_messages.to_sentence
      assert rule.save
      rule.reload
      assert_equal TENANT, rule.tenant_identifier
      assert_equal PROGRAM, rule.program_identifier
      assert_equal 5000, rule.state_share_basis_points
      assert_equal 5000, rule.local_share_basis_points
      assert_equal Date.new(2026, 1, 1), rule.effective_on
      assert_equal Date.new(2026, 12, 31), rule.effective_until
    end
  end

  test "uses the corvid_program_share_rules table" do
    assert_equal "corvid_program_share_rules", Corvid::ProgramShareRule.table_name
  end

  test "an uneven split that sums to 10000 is valid" do
    with_tenant(TENANT) do
      assert build_rule(state_share_basis_points: 3333, local_share_basis_points: 6667).valid?
      assert build_rule(state_share_basis_points: 0, local_share_basis_points: 10_000).valid?
      assert build_rule(state_share_basis_points: 10_000, local_share_basis_points: 0).valid?
    end
  end

  test "a one-day rule (effective_until equal to effective_on) is valid" do
    with_tenant(TENANT) do
      day = Date.new(2026, 4, 1)
      rule = build_rule(effective_on: day, effective_until: day)
      assert rule.valid?, rule.errors.full_messages.to_sentence
      assert rule.save
    end
  end

  test "blank tenant_identifier is invalid" do
    with_tenant(TENANT) do
      rule = build_rule
      rule.tenant_identifier = ""
      refute rule.valid?
      assert rule.errors[:tenant_identifier].any?
    end
  end

  test "blank program_identifier is invalid" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        rule = build_rule(program_identifier: blank)
        refute rule.valid?, "expected program_identifier #{blank.inspect} to be invalid"
        assert rule.errors[:program_identifier].any?
      end
    end
  end

  test "nil state_share_basis_points is invalid" do
    with_tenant(TENANT) do
      rule = build_rule(state_share_basis_points: nil)
      refute rule.valid?
      assert rule.errors[:state_share_basis_points].any?
    end
  end

  test "nil local_share_basis_points is invalid" do
    with_tenant(TENANT) do
      rule = build_rule(local_share_basis_points: nil)
      refute rule.valid?
      assert rule.errors[:local_share_basis_points].any?
    end
  end

  test "basis points below 0 are invalid even when the pair sums to 10000" do
    with_tenant(TENANT) do
      rule = build_rule(state_share_basis_points: 10_001, local_share_basis_points: -1)
      refute rule.valid?
      assert rule.errors[:state_share_basis_points].any?
      assert rule.errors[:local_share_basis_points].any?

      mirrored = build_rule(state_share_basis_points: -1, local_share_basis_points: 10_001)
      refute mirrored.valid?
      assert mirrored.errors[:state_share_basis_points].any?
      assert mirrored.errors[:local_share_basis_points].any?
    end
  end

  test "basis points above 10000 are invalid" do
    with_tenant(TENANT) do
      refute build_rule(state_share_basis_points: 10_001, local_share_basis_points: 0).valid?
      refute build_rule(state_share_basis_points: 0, local_share_basis_points: 10_001).valid?
    end
  end

  test "basis points that sum to less than 10000 are invalid" do
    with_tenant(TENANT) do
      refute build_rule(state_share_basis_points: 5000, local_share_basis_points: 4000).valid?
    end
  end

  test "basis points that sum to more than 10000 are invalid" do
    with_tenant(TENANT) do
      refute build_rule(state_share_basis_points: 6000, local_share_basis_points: 5000).valid?
    end
  end

  test "nil effective_on is invalid" do
    with_tenant(TENANT) do
      rule = build_rule(effective_on: nil)
      refute rule.valid?
      assert rule.errors[:effective_on].any?
    end
  end

  test "nil effective_until is invalid" do
    with_tenant(TENANT) do
      rule = build_rule(effective_until: nil)
      refute rule.valid?
      assert rule.errors[:effective_until].any?
    end
  end

  test "effective_until before effective_on is invalid" do
    with_tenant(TENANT) do
      rule = build_rule(effective_on: Date.new(2026, 4, 1), effective_until: Date.new(2026, 3, 31))
      refute rule.valid?
      assert rule.errors[:effective_until].any?
    end
  end

  test "is tenant scoped: the default scope raises without a tenant context" do
    assert_includes Corvid::ProgramShareRule.ancestors, Corvid::TenantScoped
    Corvid::TenantContext.reset!
    assert_raises(Corvid::MissingTenantContextError) { Corvid::ProgramShareRule.count }
  end

  test "is tenant scoped: one tenant never sees another tenant's rules" do
    with_tenant(TENANT) { build_rule.save! }
    with_tenant(OTHER_TENANT) do
      assert_equal 0, Corvid::ProgramShareRule.count
      build_rule(state_share_basis_points: 2500, local_share_basis_points: 7500).save!
    end
    with_tenant(TENANT) do
      assert_equal [ 5000 ], Corvid::ProgramShareRule.pluck(:state_share_basis_points)
    end
  end

  test "the database rejects basis points that sum to less than 10000" do
    with_tenant(TENANT) do
      rule = build_rule(state_share_basis_points: 5000, local_share_basis_points: 4000)
      assert_raises(ActiveRecord::StatementInvalid) { rule.save(validate: false) }
    end
  end

  test "the database rejects basis points that sum to more than 10000" do
    with_tenant(TENANT) do
      rule = build_rule(state_share_basis_points: 6000, local_share_basis_points: 5000)
      assert_raises(ActiveRecord::StatementInvalid) { rule.save(validate: false) }
    end
  end

  test "the database rejects effective_until before effective_on" do
    with_tenant(TENANT) do
      rule = build_rule(effective_on: Date.new(2026, 4, 1), effective_until: Date.new(2026, 3, 31))
      assert_raises(ActiveRecord::StatementInvalid) { rule.save(validate: false) }
    end
  end

  private

  def build_rule(**overrides)
    Corvid::ProgramShareRule.new({
      tenant_identifier: Corvid::TenantContext.current_tenant_identifier,
      program_identifier: PROGRAM,
      state_share_basis_points: 5000,
      local_share_basis_points: 5000,
      effective_on: Date.new(2026, 1, 1),
      effective_until: Date.new(2026, 12, 31)
    }.merge(overrides))
  end
end
