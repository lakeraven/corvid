# frozen_string_literal: true

# corvid#1180: versioned, append-only provider compensation plans and components.
class CreateCorvidCompensationPlans < ActiveRecord::Migration[8.1]
  KINDS = %w[base_salary wrvu_rate collections_percentage per_encounter per_shift fixed_adjustment].freeze
  PERIODS = %w[weekly biweekly semimonthly monthly annual].freeze
  TOKEN_PATTERN = "^[A-Za-z0-9._-]{1,64}$"
  CURRENCY_PATTERN = "^[A-Z]{3}$"
  LOCK_DATE = "((clock_timestamp() AT TIME ZONE 'UTC') + interval '14 hours')::date"
  TXN_NOW = "(now() AT TIME ZONE 'UTC')"

  def change
    create_table :corvid_compensation_plans do |t|
      t.string :tenant_identifier, :provider_token, null: false
      t.integer :version, null: false
      t.date :effective_on, null: false
      t.string :currency_iso, null: false, limit: 3, default: "USD"
      t.timestamps
    end
    create_table :corvid_compensation_plan_components do |t|
      t.bigint :compensation_plan_id, null: false
      t.string :tenant_identifier, null: false
      t.string :currency_iso, null: false, limit: 3
      t.string :kind, null: false
      t.bigint :amount_cents
      t.string :period
      t.decimal :rate_per_wrvu, precision: 12, scale: 4
      t.decimal :wrvu_threshold, precision: 12, scale: 2
      t.decimal :collections_fraction, precision: 7, scale: 6
      t.timestamps
    end
    add_indexes_checks_and_foreign_key
    create_immutability
  end

  private

  def add_indexes_checks_and_foreign_key
    add_index :corvid_compensation_plans, [ :tenant_identifier, :provider_token, :version ],
              unique: true, name: "idx_corvid_compensation_plans_tenant_provider_version"
    add_index :corvid_compensation_plans, [ :id, :tenant_identifier, :currency_iso ],
              unique: true, name: "idx_corvid_compensation_plans_id_tenant_currency"
    add_index :corvid_compensation_plan_components, :compensation_plan_id,
              name: "idx_corvid_compensation_plan_components_plan"
    add_index :corvid_compensation_plan_components, [ :compensation_plan_id, :kind ],
              unique: true, where: "kind <> 'fixed_adjustment'",
              name: "idx_corvid_compensation_plan_components_plan_kind"
    add_check_constraint :corvid_compensation_plans, "version > 0", name: "corvid_compensation_plans_version_check"
    add_check_constraint :corvid_compensation_plans, "isfinite(effective_on)",
                         name: "corvid_compensation_plans_effective_on_finite_check"
    add_check_constraint :corvid_compensation_plans, "provider_token ~ '#{TOKEN_PATTERN}'",
                         name: "corvid_compensation_plans_provider_token_shape_check"
    [ :corvid_compensation_plans, :corvid_compensation_plan_components ].each do |table|
      add_check_constraint table, "btrim(tenant_identifier) <> ''", name: "#{table}_tenant_present"
      add_check_constraint table, "currency_iso ~ '#{CURRENCY_PATTERN}'", name: "#{table}_currency_iso_check"
    end
    add_check_constraint :corvid_compensation_plan_components, in_list("kind", KINDS),
                         name: "corvid_compensation_plan_components_kind_check"
    add_check_constraint :corvid_compensation_plan_components, kind_fields_check,
                         name: "corvid_compensation_plan_components_kind_fields_check"
    add_foreign_key :corvid_compensation_plan_components, :corvid_compensation_plans,
                    column: [ :compensation_plan_id, :tenant_identifier, :currency_iso ],
                    primary_key: [ :id, :tenant_identifier, :currency_iso ],
                    name: "fk_corvid_compensation_plan_components_plan", on_delete: :cascade
  end

  def create_immutability
    functions.each { |name, body| create_function name, sql_definition: plpgsql_function(name, body) }
    [
      [ :corvid_compensation_plans_refuse_update, :corvid_compensation_plans, "BEFORE UPDATE", "corvid_compensation_refuse_update" ],
      [ :corvid_compensation_plans_set_created_at, :corvid_compensation_plans, "BEFORE INSERT", "corvid_compensation_plans_set_created_at" ],
      [ :corvid_compensation_plans_refuse_delete, :corvid_compensation_plans, "BEFORE DELETE", "corvid_compensation_plans_refuse_delete" ],
      [ :corvid_compensation_components_refuse_update, :corvid_compensation_plan_components, "BEFORE UPDATE", "corvid_compensation_refuse_update" ],
      [ :corvid_compensation_components_require_txn, :corvid_compensation_plan_components, "BEFORE INSERT", "corvid_compensation_components_require_txn" ],
      [ :corvid_compensation_components_refuse_delete, :corvid_compensation_plan_components, "BEFORE DELETE", "corvid_compensation_components_refuse_delete" ]
    ].each { |name, table, timing, function| trigger(name, table, timing, function) }
    create_trigger :corvid_compensation_plans_require_component, on: :corvid_compensation_plans,
                   sql_definition: <<~SQL.squish
                     CREATE CONSTRAINT TRIGGER corvid_compensation_plans_require_component
                     AFTER INSERT ON corvid_compensation_plans
                     DEFERRABLE INITIALLY DEFERRED
                     FOR EACH ROW EXECUTE FUNCTION corvid_compensation_plans_require_component();
                   SQL
  end

  def functions
    {
      corvid_compensation_refuse_update: <<~SQL,
        BEGIN
          RAISE EXCEPTION 'UPDATE violates append-only compensation plan rows';
        END;
      SQL
      corvid_compensation_plans_set_created_at: <<~SQL,
        BEGIN
          NEW.created_at := #{TXN_NOW};
          RETURN NEW;
        END;
      SQL
      corvid_compensation_plans_refuse_delete: <<~SQL,
        BEGIN
          IF OLD.effective_on <= #{LOCK_DATE} THEN
            RAISE EXCEPTION 'DELETE violates compensation plan lock once effective';
          END IF;
          RETURN OLD;
        END;
      SQL
      corvid_compensation_components_require_txn: <<~SQL,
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
      SQL
      corvid_compensation_components_refuse_delete: <<~SQL,
        BEGIN
          IF EXISTS (
            SELECT 1 FROM corvid_compensation_plans WHERE id = OLD.compensation_plan_id
          ) THEN
            RAISE EXCEPTION 'DELETE violates compensation plan component while plan exists';
          END IF;
          RETURN OLD;
        END;
      SQL
      corvid_compensation_plans_require_component: <<~SQL
        BEGIN
          IF EXISTS (SELECT 1 FROM corvid_compensation_plans WHERE id = NEW.id)
             AND NOT EXISTS (
               SELECT 1 FROM corvid_compensation_plan_components
               WHERE compensation_plan_id = NEW.id
             ) THEN
            RAISE EXCEPTION 'INSERT violates compensation plan requires a component';
          END IF;
          RETURN NULL;
        END;
      SQL
    }
  end

  def trigger(name, table, timing, function)
    create_trigger name, on: table, sql_definition: <<~SQL.squish
      CREATE TRIGGER #{name} #{timing} ON #{table}
      FOR EACH ROW EXECUTE FUNCTION #{function}();
    SQL
  end

  def plpgsql_function(name, body)
    "CREATE OR REPLACE FUNCTION #{name}()\nRETURNS trigger AS $$\n#{body}$$ LANGUAGE plpgsql;\n"
  end

  def kind_fields_check
    [
      "(kind = 'base_salary' AND amount_cents IS NOT NULL AND amount_cents >= 0 " \
        "AND period IS NOT NULL AND #{in_list('period', PERIODS)} AND #{unused_except(:amount_cents, :period)})",
      "(kind = 'wrvu_rate' AND rate_per_wrvu IS NOT NULL AND rate_per_wrvu >= 0 " \
        "AND rate_per_wrvu <= 99999999.9999 AND wrvu_threshold IS NOT NULL " \
        "AND wrvu_threshold >= 0 AND wrvu_threshold <= 9999999999.99 " \
        "AND #{unused_except(:rate_per_wrvu, :wrvu_threshold)})",
      "(kind = 'collections_percentage' AND collections_fraction IS NOT NULL " \
        "AND collections_fraction > 0 AND collections_fraction <= 1 AND #{unused_except(:collections_fraction)})",
      "(kind = 'per_encounter' AND amount_cents IS NOT NULL AND amount_cents >= 0 AND #{unused_except(:amount_cents)})",
      "(kind = 'per_shift' AND amount_cents IS NOT NULL AND amount_cents >= 0 AND #{unused_except(:amount_cents)})",
      "(kind = 'fixed_adjustment' AND amount_cents IS NOT NULL AND amount_cents <> 0 " \
        "AND #{unused_except(:amount_cents)})"
    ].join(" OR ")
  end

  def unused_except(*keep)
    (%i[amount_cents period rate_per_wrvu wrvu_threshold collections_fraction] - keep)
      .map { |column| "#{column} IS NULL" }.join(" AND ")
  end

  def in_list(column, values)
    "#{column} IN (#{values.map { |value| connection.quote(value) }.join(",")})"
  end
end
