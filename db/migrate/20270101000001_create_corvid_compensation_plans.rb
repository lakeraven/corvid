# frozen_string_literal: true

# corvid#1180: versioned provider compensation plans and their components.
# Amounts are bigint cents; rates are fixed-scale decimals. Rows are
# append-only. A plan is locked once its effective_on has begun anywhere
# on earth. Components may be inserted only in the plan's create transaction.
class CreateCorvidCompensationPlans < ActiveRecord::Migration[8.1]
  KINDS = %w[
    base_salary wrvu_rate collections_percentage per_encounter per_shift fixed_adjustment
  ].freeze
  PERIODS = %w[weekly biweekly semimonthly monthly annual].freeze
  TOKEN_PATTERN = "^[A-Za-z0-9._-]{1,64}$"
  LOCK_DATE = "((now() AT TIME ZONE 'UTC') + interval '14 hours')::date"
  TXN_NOW = "(now() AT TIME ZONE 'UTC')"

  def change
    create_plans_table
    create_components_table
    add_plan_indexes
    add_component_indexes
    add_plan_checks
    add_component_checks
    add_component_foreign_key
    create_immutability_functions
    create_immutability_triggers
  end

  private

  def create_plans_table
    create_table :corvid_compensation_plans do |t|
      t.string :tenant_identifier, null: false
      t.string :provider_token, null: false
      t.integer :version, null: false
      t.date :effective_on, null: false
      t.string :currency_iso, null: false, limit: 3, default: "USD"
      t.timestamps
    end
  end

  def create_components_table
    create_table :corvid_compensation_plan_components do |t|
      t.bigint :compensation_plan_id, null: false
      t.string :tenant_identifier, null: false
      t.string :currency_iso, null: false, limit: 3, default: "USD"
      t.string :kind, null: false
      t.bigint :amount_cents
      t.string :period
      t.decimal :rate_per_wrvu, precision: 12, scale: 4
      t.decimal :wrvu_threshold, precision: 12, scale: 2
      t.decimal :collections_fraction, precision: 7, scale: 6
      t.timestamps
    end
  end

  def add_plan_indexes
    add_index :corvid_compensation_plans,
              [ :tenant_identifier, :provider_token, :version ],
              unique: true,
              name: "idx_corvid_compensation_plans_tenant_provider_version"
    add_index :corvid_compensation_plans,
              [ :id, :tenant_identifier, :currency_iso ],
              unique: true,
              name: "idx_corvid_compensation_plans_id_tenant_currency"
  end

  def add_component_indexes
    add_index :corvid_compensation_plan_components,
              :compensation_plan_id,
              name: "idx_corvid_compensation_plan_components_plan"
  end

  def add_plan_checks
    add_check_constraint :corvid_compensation_plans, "version > 0",
                         name: "corvid_compensation_plans_version_check"
    add_check_constraint :corvid_compensation_plans,
                         "provider_token ~ '#{TOKEN_PATTERN}'",
                         name: "corvid_compensation_plans_provider_token_shape_check"
    add_check_constraint :corvid_compensation_plans,
                         "tenant_identifier ~ '#{TOKEN_PATTERN}'",
                         name: "corvid_compensation_plans_tenant_shape_check"
  end

  def add_component_checks
    add_check_constraint :corvid_compensation_plan_components,
                         in_list("kind", KINDS),
                         name: "corvid_compensation_plan_components_kind_check"
    add_check_constraint :corvid_compensation_plan_components,
                         "tenant_identifier ~ '#{TOKEN_PATTERN}'",
                         name: "corvid_compensation_plan_components_tenant_shape_check"
    add_check_constraint :corvid_compensation_plan_components,
                         kind_fields_check,
                         name: "corvid_compensation_plan_components_kind_fields_check"
  end

  def add_component_foreign_key
    add_foreign_key :corvid_compensation_plan_components,
                    :corvid_compensation_plans,
                    column: [ :compensation_plan_id, :tenant_identifier, :currency_iso ],
                    primary_key: [ :id, :tenant_identifier, :currency_iso ],
                    name: "fk_corvid_compensation_plan_components_plan"
  end

  def create_immutability_functions
    create_function :corvid_compensation_refuse_update, sql_definition: refuse_update_sql
    create_function :corvid_compensation_plans_set_created_at, sql_definition: set_created_at_sql
    create_function :corvid_compensation_plans_refuse_delete, sql_definition: refuse_plan_delete_sql
    create_function :corvid_compensation_components_require_txn, sql_definition: require_txn_sql
    create_function :corvid_compensation_components_refuse_delete, sql_definition: refuse_component_delete_sql
  end

  def create_immutability_triggers
    trigger :corvid_compensation_plans_refuse_update, :corvid_compensation_plans,
            "BEFORE UPDATE", "corvid_compensation_refuse_update"
    trigger :corvid_compensation_plans_set_created_at, :corvid_compensation_plans,
            "BEFORE INSERT", "corvid_compensation_plans_set_created_at"
    trigger :corvid_compensation_plans_refuse_delete, :corvid_compensation_plans,
            "BEFORE DELETE", "corvid_compensation_plans_refuse_delete"
    trigger :corvid_compensation_components_refuse_update, :corvid_compensation_plan_components,
            "BEFORE UPDATE", "corvid_compensation_refuse_update"
    trigger :corvid_compensation_components_require_txn, :corvid_compensation_plan_components,
            "BEFORE INSERT", "corvid_compensation_components_require_txn"
    trigger :corvid_compensation_components_refuse_delete, :corvid_compensation_plan_components,
            "BEFORE DELETE", "corvid_compensation_components_refuse_delete"
  end

  def trigger(name, table, timing, function)
    create_trigger name, on: table, sql_definition: <<~SQL.squish
      CREATE TRIGGER #{name} #{timing} ON #{table}
      FOR EACH ROW EXECUTE FUNCTION #{function}();
    SQL
  end

  def refuse_update_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION corvid_compensation_refuse_update()
      RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'UPDATE violates append-only compensation plan rows';
      END;
      $$ LANGUAGE plpgsql;
    SQL
  end

  def set_created_at_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION corvid_compensation_plans_set_created_at()
      RETURNS trigger AS $$
      BEGIN
        NEW.created_at := #{TXN_NOW};
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;
    SQL
  end

  def refuse_plan_delete_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION corvid_compensation_plans_refuse_delete()
      RETURNS trigger AS $$
      BEGIN
        IF OLD.effective_on <= #{LOCK_DATE} THEN
          RAISE EXCEPTION 'DELETE violates compensation plan lock once effective';
        END IF;
        RETURN OLD;
      END;
      $$ LANGUAGE plpgsql;
    SQL
  end

  def require_txn_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION corvid_compensation_components_require_txn()
      RETURNS trigger AS $$
      DECLARE
        plan_created timestamp;
      BEGIN
        SELECT created_at INTO plan_created
        FROM corvid_compensation_plans
        WHERE id = NEW.compensation_plan_id;
        IF plan_created IS DISTINCT FROM #{TXN_NOW} THEN
          RAISE EXCEPTION 'INSERT violates compensation plan create transaction';
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;
    SQL
  end

  def refuse_component_delete_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION corvid_compensation_components_refuse_delete()
      RETURNS trigger AS $$
      DECLARE
        plan_effective date;
      BEGIN
        SELECT effective_on INTO plan_effective
        FROM corvid_compensation_plans
        WHERE id = OLD.compensation_plan_id;
        IF plan_effective IS NULL OR plan_effective <= #{LOCK_DATE} THEN
          RAISE EXCEPTION 'DELETE violates compensation plan lock once effective';
        END IF;
        RETURN OLD;
      END;
      $$ LANGUAGE plpgsql;
    SQL
  end

  def kind_fields_check
    [
      base_salary_check, wrvu_rate_check, collections_check,
      amount_only_check("per_encounter"), amount_only_check("per_shift"),
      fixed_adjustment_check
    ].join(" OR ")
  end

  def unused_except(*keep)
    others = {
      amount_cents: "amount_cents IS NULL",
      period: "period IS NULL",
      rate_per_wrvu: "rate_per_wrvu IS NULL",
      wrvu_threshold: "wrvu_threshold IS NULL",
      collections_fraction: "collections_fraction IS NULL"
    }
    keep.each { |field| others.delete(field) }
    others.values.join(" AND ")
  end

  def base_salary_check
    "(kind = 'base_salary' AND amount_cents IS NOT NULL AND amount_cents >= 0 " \
      "AND period IS NOT NULL AND #{in_list('period', PERIODS)} " \
      "AND #{unused_except(:amount_cents, :period)})"
  end

  def wrvu_rate_check
    "(kind = 'wrvu_rate' AND rate_per_wrvu IS NOT NULL AND rate_per_wrvu >= 0 " \
      "AND wrvu_threshold IS NOT NULL AND wrvu_threshold >= 0 " \
      "AND #{unused_except(:rate_per_wrvu, :wrvu_threshold)})"
  end

  def collections_check
    "(kind = 'collections_percentage' AND collections_fraction IS NOT NULL " \
      "AND collections_fraction > 0 AND collections_fraction <= 1 " \
      "AND #{unused_except(:collections_fraction)})"
  end

  def amount_only_check(kind)
    "(kind = '#{kind}' AND amount_cents IS NOT NULL AND amount_cents >= 0 " \
      "AND #{unused_except(:amount_cents)})"
  end

  def fixed_adjustment_check
    "(kind = 'fixed_adjustment' AND amount_cents IS NOT NULL AND amount_cents <> 0 " \
      "AND #{unused_except(:amount_cents)})"
  end

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end
end
