# frozen_string_literal: true

# corvid#398: one row per field read from a PRC document. The extracted text and
# any corrected text live in the vault; this table stores tokens, codes, and
# the optional page, span, and confidence. A row is created pending and may
# be reviewed once (accepted, corrected, or rejected). Nothing here writes
# back to a referral, payment, claim, obligation, or determination.
class CreateCorvidExtractionCandidates < ActiveRecord::Migration[8.1]
  DOCUMENT_KINDS = %w[prc_authorization invoice].freeze
  STATUSES = %w[pending accepted corrected rejected].freeze
  REJECTION_REASONS = %w[wrong_value not_in_document illegible wrong_document].freeze
  AUTHORIZATION_FIELDS = %w[
    authorization_number service_from_on service_to_on authorized_amount vendor_identifier
  ].freeze
  INVOICE_FIELDS = %w[
    invoice_number authorization_number service_from_on service_to_on billed_amount vendor_identifier
  ].freeze

  DOCUMENT_KIND_CHECK = "document_kind IN (#{DOCUMENT_KINDS.map { |kind| "'#{kind}'" }.join(', ')})".freeze
  STATUS_CHECK = "status IN (#{STATUSES.map { |status| "'#{status}'" }.join(', ')})".freeze
  REJECTION_REASON_CHECK = <<~SQL.squish.freeze
    rejection_reason IS NULL OR rejection_reason IN (#{REJECTION_REASONS.map { |reason| "'#{reason}'" }.join(', ')})
  SQL
  FIELD_KIND_CHECK = <<~SQL.squish.freeze
    (document_kind = 'prc_authorization' AND field IN (#{AUTHORIZATION_FIELDS.map { |field| "'#{field}'" }.join(', ')}))
    OR
    (document_kind = 'invoice' AND field IN (#{INVOICE_FIELDS.map { |field| "'#{field}'" }.join(', ')}))
  SQL
  CONFIDENCE_CHECK = "confidence IS NULL OR (confidence >= 0 AND confidence <= 1)".freeze
  SOURCE_PAGE_CHECK = "source_page IS NULL OR source_page >= 1".freeze
  SPAN_CHECK = <<~SQL.squish.freeze
    (span_start IS NULL AND span_end IS NULL)
    OR (span_start IS NOT NULL AND span_end IS NOT NULL AND span_start >= 0 AND span_start < span_end)
  SQL
  DOCUMENT_TOKEN_CHECK = "btrim(document_token) <> ''".freeze
  VALUE_TOKEN_CHECK = "btrim(value_token) <> ''".freeze
  EXTRACTOR_VERSION_CHECK = "btrim(extractor_version) <> ''".freeze
  REVIEWER_CHECK = "reviewed_by_identifier IS NULL OR btrim(reviewed_by_identifier) <> ''".freeze
  CORRECTED_TOKEN_CHECK = "corrected_value_token IS NULL OR btrim(corrected_value_token) <> ''".freeze
  REVIEW_CHECK = <<~SQL.squish.freeze
    (
      status = 'pending' AND reviewed_by_identifier IS NULL AND reviewed_at IS NULL
      AND corrected_value_token IS NULL AND rejection_reason IS NULL
    ) OR (
      status = 'accepted' AND reviewed_by_identifier IS NOT NULL AND reviewed_at IS NOT NULL
      AND corrected_value_token IS NULL AND rejection_reason IS NULL
    ) OR (
      status = 'corrected' AND reviewed_by_identifier IS NOT NULL AND reviewed_at IS NOT NULL
      AND corrected_value_token IS NOT NULL AND rejection_reason IS NULL
    ) OR (
      status = 'rejected' AND reviewed_by_identifier IS NOT NULL AND reviewed_at IS NOT NULL
      AND corrected_value_token IS NULL AND rejection_reason IS NOT NULL
    )
  SQL

  def change
    create_table :corvid_extraction_candidates do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false, foreign_key: { to_table: :corvid_prc_referrals }
      t.string :document_kind, null: false
      t.string :document_token, null: false
      t.string :field, null: false
      t.string :value_token, null: false
      t.integer :source_page
      t.integer :span_start
      t.integer :span_end
      t.decimal :confidence, precision: 5, scale: 4
      t.string :extractor_version, null: false
      t.string :status, null: false
      t.string :reviewed_by_identifier
      t.datetime :reviewed_at
      t.string :corrected_value_token
      t.string :rejection_reason

      t.timestamps
    end

    add_index :corvid_extraction_candidates,
              [ :tenant_identifier, :prc_referral_id ],
              name: "idx_corvid_extraction_cand_tenant_referral"
    # One candidate per field per document, so a later write-back never
    # meets two accepted values for one field of one document.
    add_index :corvid_extraction_candidates,
              [ :tenant_identifier, :prc_referral_id, :document_token, :field ],
              unique: true, name: "idx_corvid_extraction_cand_one_per_field"

    checks.each do |name, expression|
      add_check_constraint :corvid_extraction_candidates, expression, name: name
    end
  end

  private

  def checks
    {
      "corvid_extraction_cand_document_kind_check" => DOCUMENT_KIND_CHECK,
      "corvid_extraction_cand_field_kind_check" => FIELD_KIND_CHECK,
      "corvid_extraction_cand_status_check" => STATUS_CHECK,
      "corvid_extraction_cand_rejection_reason_check" => REJECTION_REASON_CHECK,
      "corvid_extraction_cand_confidence_check" => CONFIDENCE_CHECK,
      "corvid_extraction_cand_source_page_check" => SOURCE_PAGE_CHECK,
      "corvid_extraction_cand_span_check" => SPAN_CHECK,
      "corvid_extraction_cand_document_token_check" => DOCUMENT_TOKEN_CHECK,
      "corvid_extraction_cand_value_token_check" => VALUE_TOKEN_CHECK,
      "corvid_extraction_cand_extractor_version_check" => EXTRACTOR_VERSION_CHECK,
      "corvid_extraction_cand_reviewer_check" => REVIEWER_CHECK,
      "corvid_extraction_cand_corrected_token_check" => CORRECTED_TOKEN_CHECK,
      "corvid_extraction_cand_review_check" => REVIEW_CHECK
    }
  end
end
