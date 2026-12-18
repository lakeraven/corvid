# frozen_string_literal: true

# corvid#109: optional data-governance metadata for one case or one PRC
# referral. Nil means not recorded. There is no default, a value is never
# inferred from another field or copied from the case to the referral, and
# this table is stored only — the engine does not enforce or interpret it.
# The authority, agreement, and resolution columns are opaque host-owned
# identifiers: null, or printable ASCII (no spaces) at most 255 characters.
class CreateCorvidDataGovernances < ActiveRecord::Migration[8.1]
  GOVERNABLE_TYPES = %w[Corvid::Case Corvid::PrcReferral].freeze
  SOVEREIGNTY_FRAMEWORKS = %w[ocap tribal_irb ihs_standard].freeze
  DEIDENTIFICATION_METHODS = %w[expert_determination].freeze
  IDENTIFIER_COLUMNS = %w[
    governing_authority_identifier
    governance_agreement_identifier
    resolution_identifier
  ].freeze

  def change
    create_data_governances_table
    add_data_governance_indexes
    add_data_governance_checks
  end

  private

  def create_data_governances_table
    create_table :corvid_data_governances do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :governable_type, null: false
      t.bigint :governable_id, null: false
      t.string :governing_authority_identifier
      t.string :governance_agreement_identifier
      t.string :sovereignty_framework
      t.string :deidentification_method
      t.string :resolution_identifier

      t.timestamps
    end
  end

  def add_data_governance_indexes
    add_index :corvid_data_governances, [ :governable_type, :governable_id ],
              unique: true,
              name: "idx_corvid_data_governances_governable"
    add_index :corvid_data_governances, [ :tenant_identifier, :facility_identifier ],
              name: "idx_corvid_data_governances_tenant_facility"
  end

  def add_data_governance_checks
    add_check_constraint :corvid_data_governances,
      in_list("governable_type", GOVERNABLE_TYPES),
      name: "corvid_data_governances_governable_type_check"
    add_check_constraint :corvid_data_governances,
      nullable_in_list("sovereignty_framework", SOVEREIGNTY_FRAMEWORKS),
      name: "corvid_data_governances_sovereignty_framework_check"
    add_check_constraint :corvid_data_governances,
      nullable_in_list("deidentification_method", DEIDENTIFICATION_METHODS),
      name: "corvid_data_governances_deidentification_method_check"
    add_identifier_length_checks
    add_identifier_format_checks
  end

  def add_identifier_length_checks
    IDENTIFIER_COLUMNS.each do |column|
      add_check_constraint :corvid_data_governances,
        "#{column} IS NULL OR char_length(#{column}) <= 255",
        name: "corvid_data_governances_#{column}_len"
    end
  end

  def add_identifier_format_checks
    IDENTIFIER_COLUMNS.each do |column|
      add_check_constraint :corvid_data_governances,
        "#{column} IS NULL OR #{column} ~ '^[!-~]+$'",
        name: "corvid_data_governances_#{column}_ascii"
    end
  end

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end

  def nullable_in_list(column, values)
    "#{column} IS NULL OR #{in_list(column, values)}"
  end
end
