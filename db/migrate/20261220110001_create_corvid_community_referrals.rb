# frozen_string_literal: true

# corvid#411: a community referral and its append-only transition history.
# Status codes and reason codes live here as constants so the migration
# does not load the model. The model lists must stay the same as these.
#
# The database refuses what the model also refuses, so a raw insert cannot
# bypass it: an unknown status, a whitespace-only tenant or other identifier,
# a sequence below 1, a blank actor, a reason that does not belong to the
# destination, a from_status that is not null exactly on sequence 1, or a
# (from_status, to_status) pair that is not the opening edge or an allowed
# transition. declined requires a decline reason, unable_to_reach requires
# an unreachable reason, and every other destination requires a null reason.
# from_status is null exactly when sequence is 1. A check that evaluates to
# NULL passes, so the edge expression is wrapped in COALESCE(..., false).
# Nothing in this slice shares the referral with another agency or records
# the receiving organisation's own confirmation.
class CreateCorvidCommunityReferrals < ActiveRecord::Migration[8.1]
  STATUSES = %w[
    initiated accepted scheduled delivered outcome_recorded declined unable_to_reach
  ].freeze
  DECLINE_REASONS = %w[
    client_declined capacity_full service_not_offered out_of_service_area other
  ].freeze
  UNREACHABLE_REASONS = %w[
    no_contact_after_attempts invalid_contact_information client_relocated other
  ].freeze
  # Same edges as Corvid::CommunityReferral::ALLOWED_TRANSITIONS. Duplicated
  # so this migration does not load the model.
  ALLOWED_TRANSITIONS = {
    "initiated" => %w[accepted declined unable_to_reach].freeze,
    "accepted" => %w[scheduled declined unable_to_reach].freeze,
    "scheduled" => %w[delivered declined unable_to_reach].freeze,
    "delivered" => %w[outcome_recorded].freeze,
    "outcome_recorded" => [].freeze,
    "declined" => [].freeze,
    "unable_to_reach" => [].freeze
  }.freeze

  def change
    create_referrals_table
    add_referral_indexes
    add_referral_checks
    create_transitions_table
    add_transition_indexes
    add_transition_checks
  end

  private

  def create_referrals_table
    create_table :corvid_community_referrals do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :referral_identifier, null: false
      t.string :patient_identifier, null: false
      t.string :receiving_organization_identifier, null: false
      t.string :status, null: false, default: "initiated"

      t.timestamps
    end
  end

  def add_referral_indexes
    add_index :corvid_community_referrals,
              [ :tenant_identifier, :referral_identifier ],
              unique: true,
              name: "idx_corvid_community_referrals_tenant_referral"
    add_index :corvid_community_referrals,
              [ :tenant_identifier, :status, :created_at ],
              name: "idx_corvid_community_referrals_tenant_status_created"
  end

  def add_referral_checks
    add_check_constraint :corvid_community_referrals,
      in_list("status", STATUSES),
      name: "corvid_community_referrals_status_check"
    add_present_check(:corvid_community_referrals, :referral_identifier,
                      "corvid_community_referrals_referral_id_present")
    add_present_check(:corvid_community_referrals, :patient_identifier,
                      "corvid_community_referrals_patient_id_present")
    add_present_check(:corvid_community_referrals, :receiving_organization_identifier,
                      "corvid_community_referrals_org_present_check")
    add_present_check(:corvid_community_referrals, :tenant_identifier,
                      "corvid_community_referrals_tenant_present")
  end

  def create_transitions_table
    create_table :corvid_community_referral_transitions do |t|
      t.string :tenant_identifier, null: false
      # No separate index: the unique (referral, sequence) index leads with
      # the foreign key, and a default index name would exceed 63 characters.
      t.references :community_referral, null: false, index: false,
                    foreign_key: { to_table: :corvid_community_referrals }
      t.integer :sequence, null: false
      t.string :from_status
      t.string :to_status, null: false
      t.string :actor_identifier, null: false
      t.string :reason_code
      t.datetime :occurred_at, null: false

      t.timestamps
    end
  end

  def add_transition_indexes
    add_index :corvid_community_referral_transitions,
              [ :community_referral_id, :sequence ],
              unique: true,
              name: "idx_corvid_community_referral_tx_referral_seq"
    add_index :corvid_community_referral_transitions,
              [ :tenant_identifier, :community_referral_id ],
              name: "idx_corvid_community_referral_tx_tenant_referral"
  end

  def add_transition_checks
    add_check_constraint :corvid_community_referral_transitions,
      in_list("to_status", STATUSES),
      name: "corvid_community_referral_tx_to_status_check"
    add_check_constraint :corvid_community_referral_transitions,
      "from_status IS NULL OR #{in_list('from_status', STATUSES)}",
      name: "corvid_community_referral_tx_from_status_check"
    add_present_check(:corvid_community_referral_transitions, :actor_identifier,
                      "corvid_community_referral_tx_actor_present")
    add_present_check(:corvid_community_referral_transitions, :tenant_identifier,
                      "corvid_community_referral_tx_tenant_present")
    add_check_constraint :corvid_community_referral_transitions,
      "sequence >= 1",
      name: "corvid_community_referral_tx_sequence_check"
    add_check_constraint :corvid_community_referral_transitions,
      "(sequence = 1) = (from_status IS NULL)",
      name: "corvid_community_referral_tx_sequence_from_check"
    add_check_constraint :corvid_community_referral_transitions,
      reason_for_destination_check,
      name: "corvid_community_referral_tx_reason_code_check"
    add_check_constraint :corvid_community_referral_transitions,
      allowed_edge_check,
      name: "corvid_community_referral_tx_allowed_edge_check"
  end

  def allowed_edge_check
    clauses = [ "(from_status IS NULL AND to_status = 'initiated')" ]
    ALLOWED_TRANSITIONS.each do |from_status, to_statuses|
      next if to_statuses.empty?

      clauses << "(from_status = #{connection.quote(from_status)} AND #{in_list("to_status", to_statuses)})"
    end
    "COALESCE(#{clauses.join(' OR ')}, false)"
  end

  def reason_for_destination_check
    declined = in_list("reason_code", DECLINE_REASONS)
    unreachable = in_list("reason_code", UNREACHABLE_REASONS)
    # COALESCE(..., false): NULL IN (...) is NULL, and a check that
    # evaluates to NULL passes, so without it a declined row with no reason
    # would be accepted. (PostgreSQL drops a plain "reason_code IS NOT NULL"
    # guard here when it stores the constraint.)
    <<~SQL.squish
      (to_status = 'declined' AND COALESCE(#{declined}, false))
      OR (to_status = 'unable_to_reach' AND COALESCE(#{unreachable}, false))
      OR (to_status NOT IN ('declined', 'unable_to_reach') AND reason_code IS NULL)
    SQL
  end

  def add_present_check(table, column, name)
    add_check_constraint table, "btrim(#{column}) <> ''", name: name
  end

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end
end
