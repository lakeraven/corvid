# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"

# corvid#1180: versioned provider compensation plans (spec; implementation follows).
class Corvid::CompensationPlanTest < ActiveSupport::TestCase
  include DbConstraintHelpers

  TENANT = "tnt_1180"
  OTHER_TENANT = "tnt_1180_other"
  PROVIDER = "prov-tok-1"
  OTHER_PROVIDER = "prov-tok-2"

  EFFECTIVE_V1 = Date.new(2001, 1, 1)
  EFFECTIVE_V2 = Date.new(2001, 4, 1)
  DAY_BEFORE_V2 = Date.new(2001, 3, 31)
  NOT_YET_EFFECTIVE = Date.new(2999, 6, 1)

  def base_salary_component(**overrides)
    Corvid::CompensationPlanComponent.new(
      { kind: "base_salary", amount_cents: 200_000_00, period: "annual" }.merge(overrides)
    )
  end

  def create_plan!(provider_token: PROVIDER, version:, effective_on:, components: nil, **attrs)
    Corvid::CompensationPlan.create!(
      { provider_token: provider_token, version: version, effective_on: effective_on,
        components: components || [ base_salary_component ] }.merge(attrs)
    )
  end

  def plan_row_count
    Corvid::CompensationPlan.unscoped.count
  end

  test "tables and provider token pattern are pinned" do
    assert_equal "corvid_compensation_plans", Corvid::CompensationPlan.table_name
    assert_equal "corvid_compensation_plan_components", Corvid::CompensationPlanComponent.table_name
    assert_equal(/\A[A-Za-z0-9._-]{1,64}\z/, Corvid::CompensationPlan::PROVIDER_TOKEN)
    assert Corvid::CompensationPlan.reflect_on_association(:components)
    assert_equal "Corvid::CompensationPlan", Corvid::CompensationPlanComponent.reflect_on_association(:compensation_plan).class_name
  end

  test "create! persists plan and nested components with default USD" do
    with_tenant(TENANT) do
      plan = create_plan!(version: 1, effective_on: EFFECTIVE_V1)
      assert_predicate plan, :persisted?
      assert_equal TENANT, plan.tenant_identifier
      assert_equal "USD", plan.currency_iso
      assert_equal 1, plan.components.size
      component = plan.components.first
      assert_equal "base_salary", component.kind
      assert_equal "USD", component.currency_iso
      assert_equal Money.from_amount(200_000, "USD"), component.amount
    end
  end

  test "effective_on accepts a Date or ISO date String" do
    with_tenant(TENANT) do
      from_date = create_plan!(version: 1, effective_on: EFFECTIVE_V1)
      assert_equal EFFECTIVE_V1, from_date.effective_on

      from_string = create_plan!(provider_token: OTHER_PROVIDER, version: 1, effective_on: "2001-02-01")
      assert_equal Date.new(2001, 2, 1), from_string.effective_on
    end
  end

  test "at least one component is required" do
    with_tenant(TENANT) do
      before = plan_row_count
      plan = Corvid::CompensationPlan.new(provider_token: PROVIDER, version: 9, effective_on: NOT_YET_EFFECTIVE)
      refute plan.save
      assert plan.errors[:components].any?
      assert_equal before, plan_row_count
    end
  end

  test "component currency is copied from the plan when unset; mismatch is invalid" do
    with_tenant(TENANT) do
      component = base_salary_component
      component.currency_iso = nil
      plan = create_plan!(version: 3, effective_on: NOT_YET_EFFECTIVE, components: [ component ])
      assert_equal "USD", plan.components.first.currency_iso

      bad = base_salary_component(currency_iso: "EUR")
      plan2 = Corvid::CompensationPlan.new(
        provider_token: "prov-tok-eur", version: 1, effective_on: NOT_YET_EFFECTIVE, components: [ bad ]
      )
      refute plan2.save
      assert plan2.components.first.errors[:currency_iso].any?
    end
  end

  test "per-kind fields are required and other value fields must stay nil" do
    with_tenant(TENANT) do
      wrvu = Corvid::CompensationPlanComponent.new(
        kind: "wrvu_rate", rate_per_wrvu: BigDecimal("42.5"), wrvu_threshold: BigDecimal("0")
      )
      plan = create_plan!(
        provider_token: "prov-wrvu", version: 1, effective_on: NOT_YET_EFFECTIVE, components: [ wrvu ]
      )
      row = plan.components.first
      assert_nil row.amount_cents
      assert_nil row.period
      assert_nil row.collections_fraction

      missing_threshold = Corvid::CompensationPlanComponent.new(kind: "wrvu_rate", rate_per_wrvu: 10)
      invalid = Corvid::CompensationPlan.new(
        provider_token: "prov-wrvu-bad", version: 1, effective_on: NOT_YET_EFFECTIVE,
        components: [ missing_threshold ]
      )
      refute invalid.save
      assert invalid.components.first.errors[:wrvu_threshold].any?
    end
  end

  test "amount_cents must be an Integer; decimals accept Integer BigDecimal or String not Float" do
    with_tenant(TENANT) do
      float_cents = base_salary_component(amount_cents: 100.0)
      refused = Corvid::CompensationPlan.new(
        provider_token: "prov-float-cents", version: 1, effective_on: NOT_YET_EFFECTIVE, components: [ float_cents ]
      )
      refute refused.save

      string_cents = base_salary_component(amount_cents: "10000")
      refute Corvid::CompensationPlan.new(
        provider_token: "prov-str-cents", version: 1, effective_on: NOT_YET_EFFECTIVE, components: [ string_cents ]
      ).save

      collections = Corvid::CompensationPlanComponent.new(kind: "collections_percentage", collections_fraction: 0.5)
      refute Corvid::CompensationPlan.new(
        provider_token: "prov-float-frac", version: 1, effective_on: NOT_YET_EFFECTIVE, components: [ collections ]
      ).save

      too_many_rate_decimals = Corvid::CompensationPlanComponent.new(
        kind: "wrvu_rate", rate_per_wrvu: "10.12345", wrvu_threshold: 0
      )
      refute Corvid::CompensationPlan.new(
        provider_token: "prov-rate-scale", version: 1, effective_on: NOT_YET_EFFECTIVE,
        components: [ too_many_rate_decimals ]
      ).save

      ok = Corvid::CompensationPlanComponent.new(kind: "collections_percentage", collections_fraction: "0.250000")
      assert create_plan!(
        provider_token: "prov-frac-ok", version: 1, effective_on: NOT_YET_EFFECTIVE, components: [ ok ]
      )
    end
  end

  test "money can only be set in integer cents" do
    with_tenant(TENANT) do
      refused = assert_raises(StandardError) do
        Corvid::CompensationPlanComponent.new(kind: "per_shift", amount: 10.5)
      end
      assert_includes [ NoMethodError, ActiveModel::UnknownAttributeError ], refused.class

      component = Corvid::CompensationPlanComponent.new(kind: "per_shift", amount_cents: 1050, currency_iso: "USD")
      assert_equal Money.new(1050, "USD"), component.amount

      refused = assert_raises(StandardError) do
        component.amount = Money.new(1050, "USD")
      end
      assert_includes [ NoMethodError, ActiveModel::UnknownAttributeError ], refused.class
    end
  end

  test "at most one component per kind except fixed_adjustment" do
    with_tenant(TENANT) do
      components = [
        base_salary_component,
        Corvid::CompensationPlanComponent.new(kind: "base_salary", amount_cents: 1, period: "monthly")
      ]
      dup = Corvid::CompensationPlan.new(
        provider_token: "prov-dup-kind", version: 1, effective_on: NOT_YET_EFFECTIVE, components: components
      )
      refute dup.save

      adjustments = [
        Corvid::CompensationPlanComponent.new(kind: "fixed_adjustment", amount_cents: -500),
        Corvid::CompensationPlanComponent.new(kind: "fixed_adjustment", amount_cents: 250)
      ]
      assert create_plan!(
        provider_token: "prov-adj", version: 1, effective_on: NOT_YET_EFFECTIVE, components: adjustments
      )
    end
  end

  test "version is unique per tenant and provider_token" do
    with_tenant(TENANT) do
      create_plan!(version: 7, effective_on: EFFECTIVE_V1)
      collision = Corvid::CompensationPlan.new(
        provider_token: PROVIDER, version: 7, effective_on: NOT_YET_EFFECTIVE,
        components: [ base_salary_component ]
      )
      refute collision.save
      assert collision.errors[:version].any? || collision.errors[:provider_token].any?
    end
  end

  test "in_force picks the latest effective_on on or before on for the tenant provider" do
    with_tenant(TENANT) do
      v1 = create_plan!(version: 1, effective_on: EFFECTIVE_V1)
      v2 = create_plan!(version: 2, effective_on: EFFECTIVE_V2)

      assert_equal v1, Corvid::CompensationPlan.in_force(PROVIDER, on: DAY_BEFORE_V2)
      assert_equal v2, Corvid::CompensationPlan.in_force(PROVIDER, on: EFFECTIVE_V2)
      assert_equal :none_in_force, Corvid::CompensationPlan.in_force(PROVIDER, on: EFFECTIVE_V1 - 1)
    end
  end

  test "two versions sharing the latest applicable effective_on yields ambiguous" do
    with_tenant(TENANT) do
      create_plan!(version: 1, effective_on: EFFECTIVE_V2)
      create_plan!(version: 2, effective_on: EFFECTIVE_V2)
      assert_equal :ambiguous, Corvid::CompensationPlan.in_force(PROVIDER, on: EFFECTIVE_V2)
    end
  end

  test "in_force requires a Date instance and a non-blank String provider token" do
    with_tenant(TENANT) do
      create_plan!(version: 1, effective_on: EFFECTIVE_V1)
      on = EFFECTIVE_V1
      [ nil, "2001-01-01", Time.utc(2001, 1, 1), DateTime.new(2001, 1, 1) ].each do |bad_on|
        assert_raises(ArgumentError) { Corvid::CompensationPlan.in_force(PROVIDER, on: bad_on) }
      end
      [ nil, "", "   ", :prov ].each do |bad_token|
        assert_raises(ArgumentError) { Corvid::CompensationPlan.in_force(bad_token, on: on) }
      end
    end
  end

  test "in_force ignores other tenants and other providers" do
    with_tenant(TENANT) do
      mine = create_plan!(version: 1, effective_on: EFFECTIVE_V1)
      assert_equal mine, Corvid::CompensationPlan.in_force(PROVIDER, on: EFFECTIVE_V1)
    end
    with_tenant(OTHER_TENANT) do
      assert_equal :none_in_force, Corvid::CompensationPlan.in_force(PROVIDER, on: EFFECTIVE_V1)
      create_plan!(provider_token: OTHER_PROVIDER, version: 1, effective_on: EFFECTIVE_V1)
      assert_equal :none_in_force, Corvid::CompensationPlan.in_force(PROVIDER, on: EFFECTIVE_V1)
    end
  end

  test "without tenant context create and in_force raise and create writes nothing" do
    before = Corvid::CompensationPlan.unscoped.count
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::CompensationPlan.create!(
        provider_token: PROVIDER, version: 1, effective_on: EFFECTIVE_V1, components: [ base_salary_component ]
      )
    end
    assert_equal before, Corvid::CompensationPlan.unscoped.count
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::CompensationPlan.in_force(PROVIDER, on: EFFECTIVE_V1)
    end
  end

  test "tenant_identifier that differs from current tenant context is invalid" do
    with_tenant(TENANT) do
      plan = Corvid::CompensationPlan.new(
        tenant_identifier: OTHER_TENANT, provider_token: PROVIDER, version: 1,
        effective_on: NOT_YET_EFFECTIVE, components: [ base_salary_component ]
      )
      refute plan.save
      assert plan.errors[:tenant_identifier].any?
    end
  end

  test "updates to plans and components are always refused" do
    with_tenant(TENANT) do
      plan = create_plan!(version: 1, effective_on: NOT_YET_EFFECTIVE)
      component = plan.components.first
      assert_db_rejects_update(plan, effective_on: Date.new(2999, 12, 31))
      assert_db_rejects_update(component, amount_cents: component.amount_cents + 1)

      effective = create_plan!(provider_token: OTHER_PROVIDER, version: 1, effective_on: EFFECTIVE_V1)
      assert_db_rejects_update(effective, version: 99)
    end
  end

  test "destroying an effective plan is refused; a not-yet-effective plan may be destroyed" do
    with_tenant(TENANT) do
      future = create_plan!(version: 10, effective_on: NOT_YET_EFFECTIVE)
      assert future.destroy

      live = create_plan!(provider_token: "prov-live", version: 1, effective_on: EFFECTIVE_V1)
      assert_db_rejects { Corvid::CompensationPlan.unscoped.where(id: live.id).delete_all }
      live.reload
      assert_equal EFFECTIVE_V1, live.effective_on
    end
  end

  test "a not-yet-effective plan component cannot be deleted alone; destroying the plan still removes all rows" do
    with_tenant(TENANT) do
      plan = create_plan!(version: 11, effective_on: NOT_YET_EFFECTIVE)
      component = plan.components.first
      component_id = component.id
      plan_id = plan.id

      assert_db_rejects { component.destroy }
      assert Corvid::CompensationPlanComponent.unscoped.exists?(component_id)

      assert_db_rejects { Corvid::CompensationPlanComponent.unscoped.where(id: component_id).delete_all }
      assert Corvid::CompensationPlanComponent.unscoped.exists?(component_id)

      assert plan.destroy
      assert_not Corvid::CompensationPlan.unscoped.exists?(plan_id)
      assert_not Corvid::CompensationPlanComponent.unscoped.exists?(component_id)
    end
  end

  test "plan currency_iso JPY copies to a component with unset currency" do
    with_tenant(TENANT) do
      component = base_salary_component
      plan = create_plan!(
        provider_token: "prov-jpy", version: 1, effective_on: NOT_YET_EFFECTIVE, currency_iso: "JPY",
        components: [ component ]
      )
      assert_equal "JPY", plan.currency_iso
      assert_equal "JPY", plan.components.first.currency_iso
    end
  end

  test "plan currency_iso must be uppercase ISO 4217" do
    with_tenant(TENANT) do
      plan = Corvid::CompensationPlan.new(
        provider_token: "prov-jpy-lower", version: 1, effective_on: NOT_YET_EFFECTIVE,
        currency_iso: "jpy", components: [ base_salary_component ]
      )
      refute plan.save
      assert plan.errors[:currency_iso].any?
    end
  end

  test "in_force rejects provider tokens that do not match PROVIDER_TOKEN" do
    with_tenant(TENANT) do
      create_plan!(version: 1, effective_on: EFFECTIVE_V1)
      on = EFFECTIVE_V1
      [ " prov-tok-1 ", "not valid!" ].each do |bad_token|
        assert_raises(ArgumentError) { Corvid::CompensationPlan.in_force(bad_token, on: on) }
      end
    end
  end

  test "tenant identifier with a colon can create a compensation plan" do
    with_tenant("tnt:1180") do
      plan = create_plan!(provider_token: "prov-colon-tenant", version: 1, effective_on: NOT_YET_EFFECTIVE)
      assert_predicate plan, :persisted?
      assert_equal "tnt:1180", plan.tenant_identifier
    end
  end

  test "version 2**31 is invalid without raising" do
    with_tenant(TENANT) do
      before = plan_row_count
      plan = Corvid::CompensationPlan.new(
        provider_token: "prov-big-ver", version: 2**31, effective_on: NOT_YET_EFFECTIVE,
        components: [ base_salary_component ]
      )
      refute plan.save
      assert plan.errors[:version].any?
      assert_equal before, plan_row_count
    end
  end

  test "a not-yet-effective plan created under another tenant cannot be removed cross-tenant or without tenant context" do
    plan = nil
    plan_id = nil
    component_id = nil
    with_tenant(TENANT) do
      plan = create_plan!(provider_token: "prov-iso-destroy", version: 100, effective_on: NOT_YET_EFFECTIVE)
      plan_id = plan.id
      component_id = plan.components.first.id
    end

    with_tenant(OTHER_TENANT) do
      assert refused? { plan.destroy }
      assert refused? { plan.delete }
    end

    assert_raises(Corvid::MissingTenantContextError) { plan.destroy }
    assert_raises(Corvid::MissingTenantContextError) { plan.delete }

    assert Corvid::CompensationPlan.unscoped.exists?(plan_id)
    assert Corvid::CompensationPlanComponent.unscoped.exists?(component_id)
  end

  test "in_force never returns another tenant plan from unscoped or a relation built under that tenant" do
    plan = nil
    relation = nil
    iso_provider = "prov-iso-in-force"
    with_tenant(TENANT) do
      plan = create_plan!(provider_token: iso_provider, version: 1, effective_on: EFFECTIVE_V1)
      relation = Corvid::CompensationPlan.where(version: 1)
    end

    with_tenant(OTHER_TENANT) do
      assert_equal :none_in_force, Corvid::CompensationPlan.in_force(iso_provider, on: EFFECTIVE_V1)
      assert_equal :none_in_force, Corvid::CompensationPlan.unscoped do
        Corvid::CompensationPlan.in_force(iso_provider, on: EFFECTIVE_V1)
      end
      assert_equal :none_in_force, relation.in_force(iso_provider, on: EFFECTIVE_V1)
    end

    with_tenant(TENANT) do
      assert_equal plan, Corvid::CompensationPlan.unscoped do
        Corvid::CompensationPlan.in_force(iso_provider, on: EFFECTIVE_V1)
      end
    end
  end

  test "a component for a held plan under another tenant context is invalid on tenant_identifier" do
    plan = nil
    with_tenant(TENANT) do
      plan = create_plan!(provider_token: "prov-iso-component", version: 101, effective_on: NOT_YET_EFFECTIVE)
    end

    with_tenant(OTHER_TENANT) do
      component = Corvid::CompensationPlanComponent.new(
        tenant_identifier: TENANT, compensation_plan: plan, currency_iso: "USD",
        kind: "per_encounter", amount_cents: 50_00
      )
      refute component.save
      assert component.errors[:tenant_identifier].any?
    end
  end

  test "the database refuses a raw plan insert with non-finite effective_on" do
    with_tenant(TENANT) do
      conn = ActiveRecord::Base.connection
      now = Time.current
      %w[infinity -infinity].each do |bad_on|
        assert_db_rejects do
          ActiveRecord::Base.transaction do
            plan_id = conn.select_value(<<~SQL.squish)
              INSERT INTO corvid_compensation_plans
                (tenant_identifier, provider_token, version, effective_on, currency_iso, created_at, updated_at)
              VALUES (#{conn.quote(TENANT)}, #{conn.quote("prov-eff-#{bad_on.tr('-', 'neg')}")}, 1,
                      #{conn.quote(bad_on)}::date, 'USD', #{conn.quote(now)}, #{conn.quote(now)})
              RETURNING id
            SQL
            Corvid::CompensationPlanComponent.unscoped.insert!(
              { compensation_plan_id: plan_id, tenant_identifier: TENANT, currency_iso: "USD",
                kind: "base_salary", amount_cents: 100_00, period: "monthly",
                created_at: now, updated_at: now }
            )
          end
        end
      end
    end
  end

  test "the database refuses a raw component insert with NaN wrvu decimals" do
    with_tenant(TENANT) do
      now = Time.current
      component_base = {
        tenant_identifier: TENANT, currency_iso: "USD", kind: "wrvu_rate",
        created_at: now, updated_at: now
      }
      assert_db_rejects do
        ActiveRecord::Base.transaction do
          plan = Corvid::CompensationPlan.create!(
            provider_token: "prov-nan-rate", version: 102, effective_on: NOT_YET_EFFECTIVE,
            components: [ base_salary_component ]
          )
          Corvid::CompensationPlanComponent.unscoped.insert!(
            component_base.merge(compensation_plan_id: plan.id, rate_per_wrvu: "NaN", wrvu_threshold: 0)
          )
        end
      end
      assert_db_rejects do
        ActiveRecord::Base.transaction do
          plan = Corvid::CompensationPlan.create!(
            provider_token: "prov-nan-threshold", version: 103, effective_on: NOT_YET_EFFECTIVE,
            components: [ base_salary_component ]
          )
          Corvid::CompensationPlanComponent.unscoped.insert!(
            component_base.merge(compensation_plan_id: plan.id, rate_per_wrvu: 1, wrvu_threshold: "NaN")
          )
        end
      end
    end
  end
end

# Component insert must share the plan's create transaction (non-transactional wrapper).
class Corvid::CompensationPlanTransactionBoundaryTest < ActiveSupport::TestCase
  include DbConstraintHelpers

  self.use_transactional_tests = false

  TENANT = "tnt_1180"
  PROVIDER = "prov-tok-boundary"
  FUTURE = Date.new(2999, 1, 1)

  setup do
    ActiveRecord::Base.connection.execute("TRUNCATE corvid_compensation_plan_components, corvid_compensation_plans")
  end

  teardown do
    ActiveRecord::Base.connection.execute("TRUNCATE corvid_compensation_plan_components, corvid_compensation_plans")
  end

  def base_salary_component
    Corvid::CompensationPlanComponent.new(kind: "base_salary", amount_cents: 100_00, period: "monthly")
  end

  def create_plan!(**attrs)
    Corvid::CompensationPlan.create!(
      { provider_token: PROVIDER, version: 1, effective_on: FUTURE, components: [ base_salary_component ] }.merge(attrs)
    )
  end

  test "inserting a component in a later transaction is refused" do
    plan_id = nil
    with_tenant(TENANT) { plan_id = create_plan!.id }

    assert_db_rejects do
      with_tenant(TENANT) do
        Corvid::CompensationPlanComponent.insert!(
          { compensation_plan_id: plan_id, tenant_identifier: TENANT, currency_iso: "USD",
            kind: "per_encounter", amount_cents: 50_00 }
        )
      end
    end
  end

  test "after a committed create adding a component through the association is refused" do
    plan = nil
    with_tenant(TENANT) { plan = create_plan! }

    assert_db_rejects do
      with_tenant(TENANT) do
        plan.components.create!(kind: "per_encounter", amount_cents: 75_00)
      end
    end
    with_tenant(TENANT) do
      assert_equal 1, plan.reload.components.count
    end
  end

  test "create! with an invalid component leaves no plan row" do
    with_tenant(TENANT) do
      before_plans = Corvid::CompensationPlan.unscoped.count
      before_components = Corvid::CompensationPlanComponent.unscoped.count
      bad = Corvid::CompensationPlanComponent.new(
        kind: "fixed_adjustment", amount_cents: 0 # nonzero required
      )
      assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::CompensationPlan.create!(
          provider_token: "prov-invalid-nested", version: 1, effective_on: FUTURE, components: [ bad ]
        )
      end
      assert_equal before_plans, Corvid::CompensationPlan.unscoped.count
      assert_equal before_components, Corvid::CompensationPlanComponent.unscoped.count
    end
  end

  test "a plan cannot commit without at least one component" do
    with_tenant(TENANT) do
      before = Corvid::CompensationPlan.unscoped.count
      now = Time.current
      assert_db_rejects do
        Corvid::CompensationPlan.unscoped.insert!(
          { tenant_identifier: TENANT, provider_token: "prov-insert-alone", version: 1,
            effective_on: FUTURE, currency_iso: "USD", created_at: now, updated_at: now }
        )
      end
      assert_equal before, Corvid::CompensationPlan.unscoped.count

      plan = Corvid::CompensationPlan.new(
        provider_token: "prov-save-alone", version: 2, effective_on: FUTURE
      )
      assert_db_rejects { plan.save(validate: false) }
      assert_equal before, Corvid::CompensationPlan.unscoped.count
    end
  end

  test "the database refuses a second non-fixed_adjustment component of the same kind on one plan" do
    with_tenant(TENANT) do
      before_plans = Corvid::CompensationPlan.unscoped.count
      before_components = Corvid::CompensationPlanComponent.unscoped.count
      assert_raises(ActiveRecord::RecordNotUnique) do
        ActiveRecord::Base.transaction do
          plan = Corvid::CompensationPlan.create!(
            provider_token: "prov-dup-kind-db", version: 1, effective_on: FUTURE,
            components: [ base_salary_component ]
          )
          plan.components.create!(kind: "base_salary", amount_cents: 1, period: "monthly")
        end
      end
      assert_equal before_plans, Corvid::CompensationPlan.unscoped.count
      assert_equal before_components, Corvid::CompensationPlanComponent.unscoped.count
    end
  end

  test "two fixed_adjustment components on one plan persist at the database" do
    with_tenant(TENANT) do
      adjustments = [
        Corvid::CompensationPlanComponent.new(kind: "fixed_adjustment", amount_cents: -100),
        Corvid::CompensationPlanComponent.new(kind: "fixed_adjustment", amount_cents: 200)
      ]
      plan = Corvid::CompensationPlan.create!(
        provider_token: "prov-two-adj-db", version: 1, effective_on: FUTURE, components: adjustments
      )
      assert_equal 2, plan.components.count
    end
  end
end
