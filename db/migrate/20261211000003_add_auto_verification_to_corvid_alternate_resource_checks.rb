# frozen_string_literal: true

# corvid#136: automatic alternate-resource verification. The result and the
# time are stored together or not at all. The result is null or one of
# enrolled, not_enrolled, not_verified. A technician status change does
# not clear either column.
class AddAutoVerificationToCorvidAlternateResourceChecks < ActiveRecord::Migration[8.1]
  RESULTS = %w[enrolled not_enrolled not_verified].freeze

  def change
    add_auto_verification_columns
    add_auto_verification_checks
  end

  private

  def add_auto_verification_columns
    add_column :corvid_alternate_resource_checks, :auto_verification_result, :string
    add_column :corvid_alternate_resource_checks, :auto_verified_at, :datetime
  end

  def add_auto_verification_checks
    add_check_constraint :corvid_alternate_resource_checks,
      result_sql,
      name: "corvid_arc_auto_verification_result_check"
    add_check_constraint :corvid_alternate_resource_checks,
      pair_sql,
      name: "corvid_arc_auto_verification_pair_check"
  end

  def result_sql
    quoted = RESULTS.map { |value| connection.quote(value) }.join(",")
    "auto_verification_result IS NULL OR auto_verification_result IN (#{quoted})"
  end

  def pair_sql
    <<~SQL.squish
      (auto_verification_result IS NULL AND auto_verified_at IS NULL) OR
      (auto_verification_result IS NOT NULL AND auto_verified_at IS NOT NULL)
    SQL
  end
end
