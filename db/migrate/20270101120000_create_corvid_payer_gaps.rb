# frozen_string_literal: true

class CreateCorvidPayerGaps < ActiveRecord::Migration[8.1]
  ID = "^[A-Za-z0-9._-]{1,64}$"
  TOKEN = "^[a-z]{2,4}_[A-Za-z0-9-]{1,128}$"

  def up
    create_table :corvid_payer_gap_lists do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :payer_identifier, null: false
      t.date :period_start_on, null: false
      t.date :period_end_on, null: false
      t.datetime :received_at, null: false
      t.string :source_kind, null: false
      t.string :source_version, null: false
      t.bigint :written_txid, null: false
      t.timestamps
    end
    add_index :corvid_payer_gap_lists,
              %i[tenant_identifier facility_identifier payer_identifier period_start_on period_end_on received_at],
              name: "idx_corvid_payer_gap_lists_series"
    check :corvid_payer_gap_lists, "period_end_on >= period_start_on", "period_order"
    shape :corvid_payer_gap_lists, :tenant_identifier, ID
    optional_shape :corvid_payer_gap_lists, :facility_identifier, ID
    shape :corvid_payer_gap_lists, :payer_identifier, ID
    shape :corvid_payer_gap_lists, :source_kind, "^[a-z][a-z0-9_]{0,63}$"
    shape :corvid_payer_gap_lists, :source_version, ID

    create_table :corvid_payer_gaps do |t|
      t.bigint :payer_gap_list_id, null: false
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :measure_identifier, null: false, limit: 512
      t.string :member_token, null: false
      t.string :status, null: false
      t.string :patient_identifier
      t.timestamps
    end
    add_foreign_key :corvid_payer_gaps, :corvid_payer_gap_lists, column: :payer_gap_list_id
    add_index :corvid_payer_gaps, %i[tenant_identifier patient_identifier],
              name: "idx_corvid_payer_gaps_tenant_patient"
    add_index :corvid_payer_gaps, :payer_gap_list_id, name: "idx_corvid_payer_gaps_list"
    shape :corvid_payer_gaps, :tenant_identifier, ID
    optional_shape :corvid_payer_gaps, :facility_identifier, ID
    check :corvid_payer_gaps,
          "measure_identifier ~ '^[^[:space:]]+$' AND char_length(measure_identifier) <= 512",
          "measure_identifier_shape"
    shape :corvid_payer_gaps, :member_token, TOKEN
    optional_shape :corvid_payer_gaps, :patient_identifier, ID
    check :corvid_payer_gaps, "status IN ('open','closed','unmatched')", "status"
    check :corvid_payer_gaps, "(status = 'unmatched') = (patient_identifier IS NULL)", "unmatched_patient"

    function :corvid_payer_gaps_refuse_mutation, <<~SQL.squish
      CREATE OR REPLACE FUNCTION corvid_payer_gaps_refuse_mutation() RETURNS trigger AS $$
      BEGIN RAISE EXCEPTION 'payer gap rows are append-only'; END; $$ LANGUAGE plpgsql;
    SQL
    function :corvid_payer_gap_lists_set_written_txid, <<~SQL.squish
      CREATE OR REPLACE FUNCTION corvid_payer_gap_lists_set_written_txid() RETURNS trigger AS $$
      BEGIN NEW.written_txid := txid_current(); RETURN NEW; END; $$ LANGUAGE plpgsql;
    SQL
    function :corvid_payer_gaps_require_open_list, require_open_list_sql
    %i[corvid_payer_gap_lists corvid_payer_gaps].each { |table| mutation_triggers(table) }
    trigger :corvid_payer_gap_lists_set_written_txid, :corvid_payer_gap_lists, "INSERT",
            "corvid_payer_gap_lists_set_written_txid"
    trigger :corvid_payer_gaps_require_open_list, :corvid_payer_gaps, "INSERT",
            "corvid_payer_gaps_require_open_list"
  end

  def down
    %i[corvid_payer_gaps_require_open_list corvid_payer_gaps_refuse_delete corvid_payer_gaps_refuse_update].each do |name|
      drop_trigger name, on: :corvid_payer_gaps
    end
    %i[corvid_payer_gap_lists_set_written_txid corvid_payer_gap_lists_refuse_delete corvid_payer_gap_lists_refuse_update].each do |name|
      drop_trigger name, on: :corvid_payer_gap_lists
    end
    %i[corvid_payer_gaps_require_open_list corvid_payer_gap_lists_set_written_txid corvid_payer_gaps_refuse_mutation].each { |name| drop_function name }
    drop_table :corvid_payer_gaps
    drop_table :corvid_payer_gap_lists
  end

  private

  def check(table, sql, label)
    add_check_constraint table, sql, name: "#{table}_#{label}_check"
  end

  def shape(table, column, pattern)
    check table, "#{column} ~ '#{pattern}'", "#{column}_shape"
  end

  def optional_shape(table, column, pattern)
    check table, "#{column} IS NULL OR #{column} ~ '#{pattern}'", "#{column}_shape"
  end

  def function(name, sql)
    create_function name, sql_definition: sql
  end

  def mutation_triggers(table)
    %w[UPDATE DELETE].each do |event|
      trigger :"#{table}_refuse_#{event.downcase}", table, event, "corvid_payer_gaps_refuse_mutation"
    end
  end

  def trigger(name, table, event, fn)
    create_trigger name, on: table, sql_definition: <<~SQL.squish
      CREATE TRIGGER #{name} BEFORE #{event} ON #{table}
      FOR EACH ROW EXECUTE FUNCTION #{fn}();
    SQL
  end

  def require_open_list_sql
    <<~SQL
      CREATE OR REPLACE FUNCTION corvid_payer_gaps_require_open_list() RETURNS trigger AS $$
      DECLARE list_txid bigint; list_tenant text; list_facility text;
      BEGIN
        SELECT written_txid, tenant_identifier, facility_identifier
          INTO list_txid, list_tenant, list_facility
          FROM corvid_payer_gap_lists WHERE id = NEW.payer_gap_list_id;
        IF NOT FOUND OR list_txid IS DISTINCT FROM txid_current() THEN
          RAISE EXCEPTION 'payer gap list is not open for inserts';
        END IF;
        IF NEW.tenant_identifier IS DISTINCT FROM list_tenant
           OR NEW.facility_identifier IS DISTINCT FROM list_facility THEN
          RAISE EXCEPTION 'payer gap tenant or facility does not match its list';
        END IF;
        RETURN NEW;
      END; $$ LANGUAGE plpgsql;
    SQL
  end
end
