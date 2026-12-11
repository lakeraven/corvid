# frozen_string_literal: true

# corvid#118: social care referral workflow, first slice. One row per
# referral, codes only, separate from PRC (no budget, priority, or
# authorization). part2_restricted fails closed: true unless the need
# category is present and not a Part 2 possible category. A community
# resource may be stored only when the row is not Part 2 restricted.
# Each status requires exactly the fields that status carries, and a
# community resource is stored only together with routed_at.
# Nothing in this table is a disclosure to an outside organisation.
class CreateCorvidSocialCareReferrals < ActiveRecord::Migration[8.1]
  # Keep these lists in step with Corvid::SocialCareReferral.
  STATUSES = %w[screened need_identified routed outcome_recorded closed].freeze
  NEED_CATEGORIES = %w[housing food transportation behavioral_health substance_use_treatment].freeze
  PART2_POSSIBLE_CATEGORIES = %w[behavioral_health substance_use_treatment].freeze
  CONNECTION_OUTCOMES = %w[connected not_connected].freeze
  NEED_OUTCOMES = %w[met partially_met not_met not_determined].freeze
  CLOSURE_REASONS = %w[no_need_identified patient_declined no_resource_available loop_closed].freeze
  # Absent on screened and on need_identified. need_category is separate:
  # screened may still omit it.
  SCREENED_ABSENT = %w[
    community_resource_identifier routed_at connection_outcome need_outcome
    outcome_recorded_at closure_reason closed_at
  ].freeze

  # Screened has no category yet. A referral can also close from screened
  # (no need identified, patient declined, or no resource) without ever
  # naming one, so `closed` is admitted beside the issue predicate
  # `status = 'screened' OR need_category IS NOT NULL`. Every other status
  # requires a category.
  NEED_CATEGORY_REQUIRED_SQL =
    "(status = 'screened' OR need_category IS NOT NULL) OR status = 'closed'"

  def change
    create_referrals_table
    add_referral_index
    add_code_checks
    add_invariant_checks
    add_status_shape_checks
  end

  private

  def create_referrals_table
    create_table :corvid_social_care_referrals do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :patient_identifier, null: false
      t.string :status, null: false, default: "screened"
      t.string :need_category
      t.boolean :part2_restricted, null: false, default: true
      t.string :community_resource_identifier
      t.string :connection_outcome
      t.string :need_outcome
      t.string :closure_reason
      t.datetime :routed_at
      t.datetime :outcome_recorded_at
      t.datetime :closed_at

      t.timestamps
    end
  end

  def add_referral_index
    add_index :corvid_social_care_referrals,
              [ :tenant_identifier, :patient_identifier ],
              name: "idx_corvid_social_care_referrals_tenant_patient"
  end

  def add_code_checks
    add_named_check("status", in_list("status", STATUSES))
    add_named_check("need_category", nullable_in("need_category", NEED_CATEGORIES))
    add_named_check("connection_outcome", nullable_in("connection_outcome", CONNECTION_OUTCOMES))
    add_named_check("need_outcome", nullable_in("need_outcome", NEED_OUTCOMES))
    add_named_check("closure_reason", nullable_in("closure_reason", CLOSURE_REASONS))
  end

  def add_invariant_checks
    add_named_check("need_category_required", NEED_CATEGORY_REQUIRED_SQL)
    add_named_check("part2_restricted", part2_restricted_sql)
    add_named_check("community_resource", "community_resource_identifier IS NULL OR NOT part2_restricted")
    add_named_check("patient_identifier", "btrim(patient_identifier) <> ''")
  end

  def add_status_shape_checks
    add_named_check("screened_shape", screened_shape_sql)
    add_named_check("need_identified_shape", need_identified_shape_sql)
    add_named_check("routed_shape", routed_shape_sql)
    add_named_check("outcome_recorded_shape", outcome_recorded_shape_sql)
    add_named_check("closed_shape", closed_shape_sql)
    add_named_check("resource_routed_pair", "(community_resource_identifier IS NULL) = (routed_at IS NULL)")
  end

  def add_named_check(name, expression)
    add_check_constraint :corvid_social_care_referrals, expression,
                         name: "corvid_social_care_referrals_#{name}_check"
  end

  def in_list(column, values)
    "#{column} IN (#{quote_list(values)})"
  end

  def nullable_in(column, values)
    "#{column} IS NULL OR #{in_list(column, values)}"
  end

  def part2_restricted_sql
    excluded = quote_list(PART2_POSSIBLE_CATEGORIES)
    "part2_restricted OR (need_category IS NOT NULL AND need_category NOT IN (#{excluded}))"
  end

  def quote_list(values)
    values.map { |value| connection.quote(value) }.join(",")
  end

  def screened_shape_sql
    when_status("screened", null_sql(SCREENED_ABSENT))
  end

  def need_identified_shape_sql
    when_status("need_identified", "#{present_sql(%w[need_category])} AND #{null_sql(SCREENED_ABSENT)}")
  end

  def routed_shape_sql
    present = present_sql(%w[need_category community_resource_identifier routed_at])
    absent = null_sql(%w[connection_outcome need_outcome outcome_recorded_at closure_reason closed_at])
    when_status("routed", "#{present} AND #{absent}")
  end

  def outcome_recorded_shape_sql
    present = present_sql(%w[
      need_category community_resource_identifier routed_at
      connection_outcome need_outcome outcome_recorded_at
    ])
    when_status("outcome_recorded", "#{present} AND #{null_sql(%w[closure_reason closed_at])}")
  end

  def closed_shape_sql
    body = "#{present_sql(%w[closure_reason closed_at])} AND (#{loop_closed_sql} OR #{no_need_closed_sql} OR #{early_close_sql})"
    when_status("closed", body)
  end

  def loop_closed_sql
    trail = %w[
      need_category community_resource_identifier routed_at
      connection_outcome need_outcome outcome_recorded_at
    ]
    "closure_reason = #{connection.quote('loop_closed')} AND #{present_sql(trail)}"
  end

  def no_need_closed_sql
    fields = %w[
      need_category community_resource_identifier routed_at
      connection_outcome need_outcome outcome_recorded_at
    ]
    "closure_reason = #{connection.quote('no_need_identified')} AND #{null_sql(fields)}"
  end

  def early_close_sql
    reasons = %w[patient_declined no_resource_available].map { |value| connection.quote(value) }.join(",")
    "closure_reason IN (#{reasons}) AND #{null_sql(%w[connection_outcome need_outcome outcome_recorded_at])}"
  end

  def when_status(status, expression)
    "status <> #{connection.quote(status)} OR (#{expression})"
  end

  def null_sql(columns)
    columns.map { |column| "#{column} IS NULL" }.join(" AND ")
  end

  def present_sql(columns)
    columns.map { |column| "#{column} IS NOT NULL" }.join(" AND ")
  end
end
