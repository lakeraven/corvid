# frozen_string_literal: true

module Corvid
  # Ingests extractor output as pending candidates, then accepts, corrects,
  # or rejects one pending row. `tenant:` is required. A blank tenant raises
  # MissingTenantContextError and is never taken from TenantContext.
  # `facility:` is optional. Extracted and corrected text is stored through
  # the vault before any candidate row is written. A failed ingest leaves no
  # rows. Review reads the database row, not the in-memory status.
  #
  # A referral outside this service's tenant or facility is refused on
  # ingest. Listing candidates for that referral returns an empty array.
  # Nothing here writes a referral, payment, claim, obligation, or determination.
  class DocumentExtractionReview
    include ExplicitTenantScope

    class ExtractionRefused < StandardError; end
    class AlreadyReviewed < StandardError; end

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil, extractor:, vault: nil)
      assign_explicit_scope!(tenant: tenant, facility: facility)
      raise ArgumentError, "extractor is required" if extractor.nil?

      @extractor = extractor
      @vault = vault || Corvid.vault_text_gateway
    end

    def ingest(referral:, document_kind:, document_token:)
      validate_document!(document_kind, document_token)
      guard_referral!(referral)
      fields = extracted_fields(document_token, document_kind)
      validate_fields!(fields, document_kind)
      persist_candidates(referral, document_kind, document_token, fields)
    end

    def accept(candidate, reviewer:)
      validate_reviewer!(reviewer)
      commit_review(candidate, "accepted", reviewer)
    end

    def correct(candidate, reviewer:, value:)
      validate_reviewer!(reviewer)
      validate_corrected_value!(value)
      token = store_corrected_value(candidate, value)
      commit_review(candidate, "corrected", reviewer, corrected_value_token: token)
    end

    def reject(candidate, reviewer:, reason:)
      validate_reviewer!(reviewer)
      return false unless ExtractionCandidate::REJECTION_REASONS.include?(reason)

      commit_review(candidate, "rejected", reviewer, rejection_reason: reason)
    end

    def candidates_for(referral)
      candidate_rows(referral)
    end

    def accepted_for_write_back(referral)
      candidate_rows(referral, statuses: ExtractionCandidate::WRITE_BACK_STATUSES)
    end

    private

    def validate_document!(document_kind, document_token)
      unless ExtractionCandidate::DOCUMENT_KINDS.include?(document_kind)
        raise ArgumentError, "document_kind is not allowed"
      end
      return if non_blank_string?(document_token)

      raise ArgumentError, "document_token must be a non-blank String"
    end

    def extracted_fields(document_token, document_kind)
      failed = false
      result = nil
      begin
        result = @extractor.extract(document_token: document_token, document_kind: document_kind)
      rescue NotImplementedError, StandardError
        failed = true
      end
      refuse_extraction!("document extraction failed") if failed

      result
    end

    def validate_fields!(fields, document_kind)
      refuse_extraction!("extraction result is unusable") unless fields.is_a?(Array)

      allowed = ExtractionCandidate::FIELDS_BY_KIND.fetch(document_kind)
      fields.each { |field| validate_field!(field, allowed) }
    end

    def validate_field!(field, allowed)
      return if usable_field?(field, allowed)

      refuse_extraction!("extraction field is unusable")
    end

    def usable_field?(field, allowed)
      field.is_a?(DocumentExtractor::Field) && allowed.include?(field.field) && non_blank_string?(field.value)
    end

    def persist_candidates(referral, document_kind, document_token, fields)
      invalid = false
      rows = nil
      begin
        rows = write_candidates(referral, document_kind, document_token, fields)
      rescue ActiveRecord::ActiveRecordError
        # A validation failure or a database check refusing a row: the
        # transaction has rolled back, and the original error (whose message
        # may echo row values) is not chained.
        invalid = true
      end
      refuse_extraction!("extraction candidates could not be recorded") if invalid

      rows
    end

    def write_candidates(referral, document_kind, document_token, fields)
      with_service_tenant do
        tokens = store_values(referral, fields)
        ExtractionCandidate.transaction do
          fields.zip(tokens).map do |field, token|
            create_candidate!(referral, document_kind, document_token, field, token)
          end
        end
      end
    end

    def store_values(referral, fields)
      case_token = case_token_for(referral)
      fields.map { |field| store_value(case_token, field.value) }
    end

    def store_value(case_token, text)
      failed = false
      token = nil
      begin
        token = @vault.store(case_token: case_token, kind: :extraction_value, text: text)
      rescue StandardError
        failed = true
      end
      refuse_extraction!("extraction value could not be stored") if failed

      token
    end

    def case_token_for(referral)
      record = referral&.case
      refuse_extraction!("extraction value could not be stored") if record.nil? || record.id.nil?

      record.id.to_s
    end

    def create_candidate!(referral, document_kind, document_token, field, token)
      attributes = candidate_attributes(referral, document_kind, document_token)
      ExtractionCandidate.create!(attributes.merge(field_attributes(field, token)))
    end

    def candidate_attributes(referral, document_kind, document_token)
      {
        tenant_identifier: tenant,
        facility_identifier: referral.facility_identifier,
        prc_referral: referral,
        document_kind: document_kind,
        document_token: document_token,
        status: "pending"
      }
    end

    def field_attributes(field, token)
      {
        field: field.field,
        value_token: token,
        source_page: field.page,
        span_start: field.span_start,
        span_end: field.span_end,
        confidence: field.confidence,
        extractor_version: field.extractor_version
      }
    end

    def validate_reviewer!(reviewer)
      return if non_blank_string?(reviewer)

      raise ArgumentError, "reviewer must be a non-blank String"
    end

    def validate_corrected_value!(value)
      return if non_blank_string?(value)

      raise ArgumentError, "value must be a non-blank String"
    end

    def store_corrected_value(candidate, value)
      with_service_tenant do
        row = visible_candidate!(candidate)
        @vault.store(case_token: case_token_for(row.prc_referral), kind: :extraction_value, text: value)
      end
    end

    def commit_review(candidate, status, reviewer, corrected_value_token: nil, rejection_reason: nil)
      with_service_tenant do
        ExtractionCandidate.transaction do
          row = visible_candidate!(candidate, lock: true)
          raise AlreadyReviewed, "candidate has already been reviewed" unless row.status == "pending"

          save_review!(row, status, reviewer, corrected_value_token, rejection_reason)
        end
        candidate.reload
      end
      candidate
    end

    def save_review!(row, status, reviewer, corrected_value_token, rejection_reason)
      row.status = status
      row.reviewed_by_identifier = reviewer
      row.reviewed_at = Time.current
      row.corrected_value_token = corrected_value_token if corrected_value_token
      row.rejection_reason = rejection_reason if rejection_reason
      row.save!
    end

    def visible_candidate!(candidate, lock: false)
      assert_candidate_persisted!(candidate)
      row = load_candidate(candidate, lock)
      assert_candidate_facility!(row)
      row
    end

    def assert_candidate_persisted!(candidate)
      return if candidate.respond_to?(:id) && !candidate.id.nil?

      raise CrossTenantAccessError, "candidate is not persisted"
    end

    def load_candidate(candidate, lock)
      scope = ExtractionCandidate.unscoped.where(tenant_identifier: tenant, id: candidate.id)
      row = (lock ? scope.lock : scope).first
      return row if row

      raise CrossTenantAccessError, "candidate is not in the service tenant"
    end

    def assert_candidate_facility!(row)
      return if facility.nil? || row.facility_identifier == facility

      raise CrossTenantAccessError, "candidate facility does not match service facility"
    end

    def candidate_rows(referral, statuses: nil)
      return [] unless referral_visible?(referral)

      scope = ExtractionCandidate.unscoped.where(tenant_identifier: tenant, prc_referral_id: referral.id)
      scope = scope.where(facility_identifier: facility) if facility
      scope = scope.where(status: statuses) if statuses
      scope.order(:id).to_a
    end

    # guard_referral! refuses a referral outside this service. Listing that
    # referral is an empty array: no rows, and no cross-tenant error for a query.
    def referral_visible?(referral)
      guard_referral!(referral)
      true
    rescue CrossTenantAccessError
      false
    end

    def non_blank_string?(value)
      value.instance_of?(String) && !value.strip.empty?
    end

    def refuse_extraction!(message)
      raise ExtractionRefused, message, cause: nil
    end
  end
end
