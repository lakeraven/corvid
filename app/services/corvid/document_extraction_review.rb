# frozen_string_literal: true

module Corvid
  # Ingests extractor output as pending candidates, then accepts, corrects,
  # or rejects one pending row. `tenant:` is required. A blank tenant raises
  # MissingTenantContextError and is never taken from TenantContext.
  # `facility:` is optional. Extracted and corrected text is stored through
  # the vault before any candidate row is written. A failed ingest leaves no
  # candidate rows. Review reads the database row, not the in-memory status.
  #
  # After extraction and before any value is vaulted, the referral row is
  # read again, bypassing the query cache; under the ingest lock it is read
  # once more. A missing row, or a tenant, facility, or case that no longer
  # matches the values used for this ingest, is refused. The first recheck
  # means a change made during extraction vaults nothing. A change in the
  # short window between that recheck and the locked one is still refused
  # and leaves no candidate rows, but vault entries already written in that
  # window remain: the vault has no delete. A referral outside this
  # service's tenant or facility is refused on ingest. Listing candidates for
  # that referral returns an empty array.
  # Nothing here writes a referral, payment, claim, obligation, or determination.
  class DocumentExtractionReview
    include ExplicitTenantScope

    class ExtractionRefused < StandardError; end
    class AlreadyReviewed < StandardError; end

    # Errors from the extractor or the vault that are turned into a refusal
    # with a fixed message and no cause. Interrupts, exits and NoMemoryError
    # still propagate.
    CONTAINED_ERRORS = [ StandardError, ScriptError, SecurityError, SystemStackError ].freeze

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil, extractor:, vault: nil)
      assign_explicit_scope!(tenant: tenant, facility: facility)
      raise ArgumentError, "extractor is required" if extractor.nil?

      @extractor = extractor
      @vault = vault || Corvid.vault_text_gateway
    end

    def ingest(referral:, document_kind:, document_token:)
      validate_referral!(referral)

      validate_document!(document_kind, document_token)
      guard_referral!(referral)
      stored_facility, stored_case_id = persisted_facility!(referral)
      refuse_repeat_ingest!(referral, document_token)
      fields = extracted_fields(document_token, document_kind)
      validate_fields!(fields, document_kind)
      persist_candidates(referral, stored_facility, stored_case_id, document_kind, document_token, fields)
    end

    def accept(candidate, reviewer:)
      validate_reviewer!(reviewer)
      validate_candidate_type!(candidate)
      commit_review(candidate, "accepted", reviewer)
    end

    def correct(candidate, reviewer:, value:)
      validate_reviewer!(reviewer)
      validate_corrected_value!(value)
      validate_candidate_type!(candidate)
      token = store_corrected_value(candidate, value)
      commit_review(candidate, "corrected", reviewer, corrected_value_token: token)
    end

    def reject(candidate, reviewer:, reason:)
      validate_reviewer!(reviewer)
      validate_candidate_type!(candidate)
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
      return if code?(document_token)

      raise ArgumentError, "document_token must be an opaque code"
    end

    def extracted_fields(document_token, document_kind)
      failed = false
      result = nil
      begin
        # guard_referral! has already called guard_ambient_tenant!.
        result = with_service_tenant do
          @extractor.extract(document_token: document_token, document_kind: document_kind)
        end
      rescue *CONTAINED_ERRORS
        # ScriptError covers NotImplementedError and LoadError.
        failed = true
      end
      refuse_extraction!("document extraction failed") if failed

      result
    end

    def validate_fields!(fields, document_kind)
      refuse_extraction!("extraction result is unusable") unless fields.is_a?(Array)

      allowed = ExtractionCandidate::FIELDS_BY_KIND.fetch(document_kind)
      fields.each { |field| validate_field!(field, allowed) }
      # One candidate per field per document: two values for one field
      # would leave a later write-back with no defined winner.
      names = fields.map(&:field)
      refuse_extraction!("extraction result repeats a field") unless names.uniq.size == names.size
    end

    # The facility the candidate inherits is the stored one, returned with
    # the case id read before extraction. guard_referral! compares the
    # in-memory facility to the stored one only when the service has a
    # facility, so an unsaved change is refused here rather than copied
    # onto the candidate. The case is checked the same way: values are
    # vaulted under the case token, so an unsaved case change would file
    # them under another case.
    def persisted_facility!(referral)
      stored_facility, stored_case_id = referral.class.unscoped.where(id: referral.id)
        .pick(:facility_identifier, :case_id)
      unless stored_facility == referral.facility_identifier
        raise CrossTenantAccessError, "referral facility does not match the stored referral"
      end
      unless !stored_case_id.nil? && referral.case_id == stored_case_id && loaded_case_matches?(referral, stored_case_id)
        raise CrossTenantAccessError, "referral case does not match the stored referral"
      end

      [ stored_facility, stored_case_id ]
    end

    # Only an already loaded case is compared: loading it here would run a
    # tenant-scoped read outside with_service_tenant.
    def loaded_case_matches?(referral, stored_case_id)
      association = referral.association(:case)
      return true unless association.loaded?

      target = association.target
      !target.nil? && target.id == stored_case_id && target.tenant_identifier == tenant
    end

    def validate_referral!(referral)
      raise ArgumentError, "referral must be a Corvid::PrcReferral" unless referral.instance_of?(PrcReferral)
      # An unsaved referral would be inserted by the candidate's belongs_to
      # autosave; this service never writes a referral.
      raise ArgumentError, "referral must be saved" if referral.new_record? || referral.id.nil?
    end

    # A document already ingested for this referral is refused before the
    # extractor runs, so nothing is vaulted. The unique index backs this up.
    def refuse_repeat_ingest!(referral, document_token)
      exists = ExtractionCandidate.unscoped.where(
        tenant_identifier: tenant, prc_referral_id: referral.id, document_token: document_token
      ).exists?
      refuse_extraction!("document has already been ingested for this referral") if exists
    end

    def validate_field!(field, allowed)
      return if usable_field?(field, allowed)

      refuse_extraction!("extraction field is unusable")
    end

    def usable_field?(field, allowed)
      field.is_a?(DocumentExtractor::Field) && allowed.include?(field.field) && non_blank_string?(field.value)
    end

    def persist_candidates(referral, stored_facility, stored_case_id, document_kind, document_token, fields)
      invalid = false
      rows = nil
      begin
        rows = write_candidates(
          referral, stored_facility, stored_case_id, document_kind, document_token, fields
        )
      rescue ActiveRecord::ActiveRecordError, ActiveModel::RangeError
        # A validation failure or a database check refusing a row: the
        # transaction has rolled back, and the original error (whose message
        # may echo row values) is not chained. CrossTenantAccessError is not
        # an ActiveRecord error, so a stored-referral refusal propagates; the
        # unlocked recheck refuses before any vault call, and the locked one
        # inside the savepoint leaves no candidate rows.
        invalid = true
      end
      refuse_extraction!("extraction candidates could not be recorded") if invalid

      rows
    end

    def write_candidates(referral, stored_facility, stored_case_id, document_kind, document_token, fields)
      with_service_tenant do
        vaulted_case_id = case_id_for_vault(referral)
        assert_stored_referral!(referral.id, stored_facility, stored_case_id, vaulted_case_id)
        tokens = store_values(vaulted_case_id, fields)
        # requires_new: a savepoint, so a refused ingest rolls back its own
        # rows even inside a caller's transaction that rescues the refusal.
        ExtractionCandidate.transaction(requires_new: true) do
          assert_stored_referral!(referral.id, stored_facility, stored_case_id, vaulted_case_id, lock: true)
          refuse_repeat_ingest!(referral, document_token)
          fields.zip(tokens).map do |field, token|
            create_candidate!(referral, stored_facility, document_kind, document_token, field, token)
          end
        end
      end
    end

    # The stored tenant, facility, and case are read again, bypassing the
    # query cache, and must still be the values used for this ingest. The
    # case id is the one whose token is used for the vault writes, and it
    # must still be the case id read before extraction. A missing row is a
    # refusal.
    #
    # It runs twice with identical rules. Without the lock, after extraction
    # and before any vault call, so a referral changed or deleted during
    # extraction vaults nothing; the row lock is not held across the vault,
    # an external call. Then with the lock, inside the savepoint before any
    # candidate row is written; the lock serializes ingests of one referral.
    # A change in the window between the two is refused there and leaves no
    # candidate rows, but the vault entries written in that window remain:
    # the vault has no delete.
    def assert_stored_referral!(referral_id, stored_facility, stored_case_id, vaulted_case_id, lock: false)
      row = stored_referral_row(referral_id, lock: lock)
      return if stored_referral_matches?(row, stored_facility, stored_case_id, vaulted_case_id)

      raise CrossTenantAccessError, "stored referral does not match the referral used for extraction"
    end

    def stored_referral_row(referral_id, lock:)
      PrcReferral.uncached do
        scope = PrcReferral.unscoped.where(id: referral_id)
        scope = scope.lock if lock
        scope.pick(:tenant_identifier, :facility_identifier, :case_id)
      end
    end

    def stored_referral_matches?(row, stored_facility, stored_case_id, vaulted_case_id)
      return false if row.nil?

      row_tenant, row_facility, row_case_id = row
      row_tenant.present? && row_tenant == tenant &&
        row_facility == stored_facility &&
        (facility.nil? || row_facility == facility) &&
        !row_case_id.nil? && row_case_id == vaulted_case_id &&
        vaulted_case_id == stored_case_id
    end

    def store_values(case_id, fields)
      fields.map { |field| store_value(case_id.to_s, field.value) }
    end

    def store_value(case_token, text)
      failed = false
      token = nil
      begin
        token = @vault.store(case_token: case_token, kind: :extraction_value, text: text)
      rescue *CONTAINED_ERRORS
        failed = true
      end
      refuse_extraction!("extraction value could not be stored") if failed || !usable_token?(token, text)

      token
    end

    def case_token_for(referral)
      case_id_for_vault(referral).to_s
    end

    # The id returned here is the one stringified into the vault case token.
    # Callers that re-check the locked referral carry this id; they do not
    # read the in-memory referral again.
    def case_id_for_vault(referral)
      record = referral&.case
      refuse_extraction!("extraction value could not be stored") if record.nil? || record.id.nil?
      refuse_extraction!("extraction value could not be stored") unless record.tenant_identifier == tenant

      record.id
    end

    def create_candidate!(referral, stored_facility, document_kind, document_token, field, token)
      attributes = candidate_attributes(referral, stored_facility, document_kind, document_token)
      ExtractionCandidate.create!(attributes.merge(field_attributes(field, token)))
    end

    def candidate_attributes(referral, stored_facility, document_kind, document_token)
      {
        tenant_identifier: tenant,
        facility_identifier: stored_facility,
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
      return if code?(reviewer)

      raise ArgumentError, "reviewer must be an opaque identifier"
    end

    def validate_corrected_value!(value)
      return if non_blank_string?(value)

      raise ArgumentError, "value must be a non-blank String"
    end

    # The row is checked (unlocked) before the text is vaulted, so a
    # correction of an already reviewed candidate stores nothing. The locked
    # check in commit_review still decides. A vault failure is raised with a
    # fixed message and no cause: an adapter's message may hold the text.
    def store_corrected_value(candidate, value)
      guard_ambient_tenant!
      with_service_tenant do
        row = visible_candidate!(candidate)
        raise AlreadyReviewed, "candidate has already been reviewed" unless row.status == "pending"

        vault_corrected_value(case_token_for(row.prc_referral), value)
      end
    end

    def vault_corrected_value(case_token, value)
      failed = false
      token = nil
      begin
        token = @vault.store(case_token: case_token, kind: :extraction_value, text: value)
      rescue *CONTAINED_ERRORS
        failed = true
      end
      if failed || !usable_token?(token, value)
        raise VaultTextGateway::StoreError, "corrected value could not be stored", cause: nil
      end

      token
    end

    # A token must be a non-blank String and must not be the text itself: a
    # vault that echoes its input would put the text in a token column.
    def usable_token?(token, text)
      code?(token) && token != text
    end

    def code?(value)
      value.instance_of?(String) && value.match?(ExtractionCandidate::TOKEN_FORMAT)
    end

    def validate_candidate_type!(candidate)
      return if candidate.instance_of?(ExtractionCandidate)

      raise ArgumentError, "candidate must be a Corvid::ExtractionCandidate"
    end

    def commit_review(candidate, status, reviewer, corrected_value_token: nil, rejection_reason: nil)
      guard_ambient_tenant!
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
      raise ArgumentError, "referral must be a Corvid::PrcReferral" unless referral.instance_of?(PrcReferral)

      guard_ambient_tenant!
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
