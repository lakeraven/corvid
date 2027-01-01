# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"

# Database guarantees for corvid#1180 compensation plans.
class Corvid::CompensationPlanDatabaseTest < ActiveSupport::TestCase
  include DbConstraintHelpers

  TENANT = "tnt_1180_db"
  OTHER_TENANT = "tnt_1180_db_other"
  PROVIDER = "prov-tok-db"
  FUTURE = Date.new(2999, 6, 1)
  PAST = Date.new(2001, 1, 1)

  def base_salary_component
    Corvid::CompensationPlanComponent.new(kind: "base_salary", amount_cents: 100_00, period: "monthly")
  end

  def adjustment_component
    Corvid::CompensationPlanComponent.new(kind: "fixed_adjustment", amount_cents: 1)
  end

  def create_plan!(provider_token: PROVIDER, version: 1, effective_on: FUTURE, components: nil)
    Corvid::CompensationPlan.create!(
      provider_token: provider_token, version: version, effective_on: effective_on,
      components: components || [ base_salary_component ]
    )
  end

  def lock_date
    ActiveRecord::Base.connection.select_value(
      "SELECT ((clock_timestamp() AT TIME ZONE 'UTC') + interval '14 hours')::date"
    ).to_date
  end

  def insert_component!(attrs)
    Corvid::CompensationPlanComponent.unscoped.insert!(attrs)
  end

  test "deleting a component of an effective plan is refused" do
    with_tenant(TENANT) do
      plan = create_plan!(effective_on: PAST)
      component = plan.components.first
      assert_db_rejects { Corvid::CompensationPlanComponent.unscoped.where(id: component.id).delete_all }
      assert_equal 1, plan.reload.components.count
    end
  end

  test "a raw component insert with another tenant or currency than the plan is refused" do
    with_tenant(TENANT) do
      plan = create_plan!
      attrs = {
        compensation_plan_id: plan.id, tenant_identifier: TENANT, currency_iso: "USD",
        kind: "per_encounter", amount_cents: 50_00, created_at: Time.current, updated_at: Time.current
      }
      assert_db_rejects { insert_component!(attrs.merge(tenant_identifier: OTHER_TENANT)) }
      assert_db_rejects { insert_component!(attrs.merge(kind: "per_shift", currency_iso: "EUR")) }
      insert_component!(attrs)
    end
  end

  test "per-kind CHECK refuses raw bad rows" do
    with_tenant(TENANT) do
      plan = create_plan!(components: [ adjustment_component ])
      base = {
        compensation_plan_id: plan.id, tenant_identifier: TENANT, currency_iso: "USD",
        created_at: Time.current, updated_at: Time.current
      }

      salary = base.merge(kind: "base_salary", amount_cents: 1, period: "monthly")
      assert_db_rejects { insert_component!(salary.merge(period: nil)) }
      insert_component!(salary)

      adjustment = base.merge(kind: "fixed_adjustment", amount_cents: 1)
      assert_db_rejects { insert_component!(adjustment.merge(amount_cents: 0)) }
      insert_component!(adjustment)

      wrvu = base.merge(kind: "wrvu_rate", rate_per_wrvu: 1, wrvu_threshold: 0)
      assert_db_rejects { insert_component!(wrvu.merge(wrvu_threshold: nil)) }
      insert_component!(wrvu)

      known_kind = base.merge(kind: "per_encounter", amount_cents: 1)
      assert_db_rejects { insert_component!(known_kind.merge(kind: "unknown_kind")) }
      insert_component!(known_kind)
    end
  end

  test "the +14h lock boundary refuses delete on the lock date and allows the next day" do
    with_tenant(TENANT) do
      locked = create_plan!(provider_token: "prov-lock-on", effective_on: lock_date)
      open = create_plan!(provider_token: "prov-lock-after", effective_on: lock_date + 1)

      assert_db_rejects { Corvid::CompensationPlan.unscoped.where(id: locked.id).delete_all }
      assert Corvid::CompensationPlan.unscoped.exists?(locked.id)

      Corvid::CompensationPlan.unscoped.where(id: open.id).delete_all
      assert_not Corvid::CompensationPlan.unscoped.exists?(open.id)
      assert_not Corvid::CompensationPlanComponent.unscoped.exists?(compensation_plan_id: open.id)
    end
  end
end
