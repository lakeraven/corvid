# frozen_string_literal: true

class CreateCorvidApiCallRollups < ActiveRecord::Migration[8.1]
  # Same set as corvid_api_call_logs_api_name_check.
  API_NAMES = %w[pas patient_access provider_access payer_to_payer].freeze

  def change
    create_table :corvid_api_call_rollups do |t|
      t.string :tenant_identifier, null: false
      t.string :api_name, null: false
      t.string :endpoint, null: false
      t.integer :year, null: false
      t.integer :month, null: false
      t.bigint :total_calls, null: false, default: 0
      t.timestamps
    end

    add_index :corvid_api_call_rollups,
      [ :tenant_identifier, :api_name, :endpoint, :year, :month ],
      unique: true,
      name: "idx_corvid_api_call_rollups_key"

    add_check_constraint :corvid_api_call_rollups,
      "month BETWEEN 1 AND 12",
      name: "corvid_api_call_rollups_month_check"
    add_check_constraint :corvid_api_call_rollups,
      "total_calls >= 0",
      name: "corvid_api_call_rollups_total_calls_check"
    add_check_constraint :corvid_api_call_rollups,
      "api_name IN (#{API_NAMES.map { |s| "'#{s}'" }.join(',')})",
      name: "corvid_api_call_rollups_api_name_check"

    create_table :corvid_api_call_rollup_periods do |t|
      t.string :tenant_identifier, null: false
      t.integer :year, null: false
      t.integer :month, null: false
      t.boolean :complete, null: false, default: false
      t.bigint :source_calls, null: false
      t.datetime :rolled_up_at, null: false
      t.string :time_zone, null: false
      t.timestamps
    end

    add_index :corvid_api_call_rollup_periods,
      [ :tenant_identifier, :year, :month ],
      unique: true,
      name: "idx_corvid_api_call_rollup_periods_key"

    add_check_constraint :corvid_api_call_rollup_periods,
      "month BETWEEN 1 AND 12",
      name: "corvid_api_call_rollup_periods_month_check"
    add_check_constraint :corvid_api_call_rollup_periods,
      "source_calls >= 0",
      name: "corvid_api_call_rollup_periods_source_calls_check"
  end
end
