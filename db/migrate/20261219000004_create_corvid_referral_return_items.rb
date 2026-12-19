# frozen_string_literal: true

# corvid#1004: return items on a referral, each order or document the outside
# provider sends back for it, and the append-only status trail of each item.
# Codes and tokens only (ADR 0003): the source document is a vault document
# token (dc_ plus a ULID) and only the KINDS of identifier a person matched are
# stored, never their values. The evidence rules per event (distinct known
# identifier kinds, token shape, an opaque ASCII actor, a finite occurred_at
# from 2000 on, a one-dimensional kinds array) are check constraints, so a raw
# insert that skips the model is refused too. The order of events is not enforced here; the read
# side refuses an empty or out-of-order trail.
class CreateCorvidReferralReturnItems < ActiveRecord::Migration[8.1]
  KINDS = %w[order consult_note result].freeze
  SOURCE_CHANNELS = %w[fax portal fhir staff_entry].freeze
  REFERRAL_TYPES = %w[Corvid::PrcReferral].freeze
  STATUSES = %w[expected received accepted completed rejected].freeze
  REJECTION_REASONS = %w[wrong_patient illegible needs_resend].freeze
  IDENTIFIER_KINDS = %w[name date_of_birth medical_record_number address phone].freeze
  # An opaque ASCII actor or recorder identifier. The trailing - in the
  # bracket expression is literal.
  OPAQUE_IDENTIFIER = "^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$"
  # A facility is NULL or non-blank and unpadded. Whether it is the parent's
  # crosses tables, so the model and the read side check that.
  FACILITY_IDENTIFIER_CHECK =
    "facility_identifier IS NULL OR (btrim(facility_identifier) <> '' AND facility_identifier = btrim(facility_identifier))"

  def change
    create_table :corvid_referral_return_items do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :referral_type, null: false
      t.bigint :referral_id, null: false
      t.string :kind, null: false
      t.string :source_channel, null: false
      t.string :recorded_by_identifier, null: false

      t.timestamps
    end

    add_index :corvid_referral_return_items,
              [ :tenant_identifier, :referral_type, :referral_id ],
              name: "idx_corvid_return_items_tenant_referral"

    add_check_constraint :corvid_referral_return_items,
      "kind IN (#{quoted(KINDS)})",
      name: "corvid_return_items_kind_check"
    add_check_constraint :corvid_referral_return_items,
      "source_channel IN (#{quoted(SOURCE_CHANNELS)})",
      name: "corvid_return_items_source_channel_check"
    add_check_constraint :corvid_referral_return_items,
      "referral_type IN (#{quoted(REFERRAL_TYPES)})",
      name: "corvid_return_items_referral_type_check"
    add_check_constraint :corvid_referral_return_items,
      "recorded_by_identifier ~ '#{OPAQUE_IDENTIFIER}'",
      name: "corvid_return_items_recorded_by_format_check"
    add_check_constraint :corvid_referral_return_items,
      FACILITY_IDENTIFIER_CHECK,
      name: "corvid_return_items_facility_identifier_check"

    # The association is polymorphic, but the referral_type check above pins
    # every row to Corvid::PrcReferral, so referral_id can carry a plain
    # foreign key. A second referral class will need a new design, not a
    # wider referral_type check.
    add_foreign_key :corvid_referral_return_items, :corvid_prc_referrals, column: :referral_id

    create_table :corvid_referral_return_item_events do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :referral_return_item, null: false, index: false,
                    foreign_key: { to_table: :corvid_referral_return_items }
      t.string :status, null: false
      t.datetime :occurred_at, null: false
      t.string :actor_identifier, null: false
      t.string :source_document_token
      t.string :match_identifier_kinds, array: true, null: false, default: []
      t.string :rejection_reason

      t.timestamps
    end

    add_index :corvid_referral_return_item_events,
              [ :referral_return_item_id, :id ],
              name: "idx_corvid_return_item_events_item_id"

    add_check_constraint :corvid_referral_return_item_events,
      "status IN (#{quoted(STATUSES)})",
      name: "corvid_return_item_events_status_check"
    add_check_constraint :corvid_referral_return_item_events,
      "rejection_reason IS NULL OR rejection_reason IN (#{quoted(REJECTION_REASONS)})",
      name: "corvid_return_item_events_rejection_reason_check"
    add_check_constraint :corvid_referral_return_item_events,
      "actor_identifier ~ '#{OPAQUE_IDENTIFIER}'",
      name: "corvid_return_item_events_actor_format_check"
    add_check_constraint :corvid_referral_return_item_events,
      FACILITY_IDENTIFIER_CHECK,
      name: "corvid_return_item_events_facility_identifier_check"
    add_check_constraint :corvid_referral_return_item_events,
      "occurred_at >= '2000-01-01 00:00:00' AND isfinite(occurred_at)",
      name: "corvid_return_item_events_occurred_at_range_check"
    add_check_constraint :corvid_referral_return_item_events,
      "array_ndims(match_identifier_kinds) IS NULL OR array_ndims(match_identifier_kinds) = 1",
      name: "corvid_return_item_events_match_kinds_ndims_check"
    add_check_constraint :corvid_referral_return_item_events,
      evidence_rule,
      name: "corvid_return_item_events_evidence_check"
  end

  private

  def quoted(values)
    values.map { |s| "'#{s}'" }.join(",")
  end

  # Together with the <@ allowlist, the sum counts DISTINCT known kinds, so a
  # repeated kind does not count twice. No function or trigger, so the Ruby
  # schema dump keeps it. The database checks each event's evidence, not
  # the order of events.
  def distinct_kinds_count
    IDENTIFIER_KINDS.map { |k| "(CASE WHEN '#{k}' = ANY(match_identifier_kinds) THEN 1 ELSE 0 END)" }.join(" + ")
  end

  def evidence_rule
    <<~SQL.squish
      CASE status
        WHEN 'received' THEN
          source_document_token IS NOT NULL
          AND source_document_token ~ '^dc_[0-7][0-9A-HJKMNP-TV-Z]{25}$'
          AND (#{distinct_kinds_count}) >= 2
          AND match_identifier_kinds <@ ARRAY[#{quoted(IDENTIFIER_KINDS)}]::varchar[]
          AND rejection_reason IS NULL
        WHEN 'rejected' THEN
          rejection_reason IS NOT NULL
          AND source_document_token IS NULL
          AND cardinality(match_identifier_kinds) = 0
        ELSE
          source_document_token IS NULL
          AND rejection_reason IS NULL
          AND cardinality(match_identifier_kinds) = 0
      END
    SQL
  end
end
