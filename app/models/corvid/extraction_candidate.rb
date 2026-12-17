# frozen_string_literal: true

module Corvid
  # One field read from a PRC document, held until a person accepts, corrects,
  # or rejects it. The extracted text is a vault token (ADR 0003). A pending
  # or rejected row has no effective value, and a missing row is not a value.
  #
  # Created pending, with no review metadata. A validation and a before_create
  # callback enforce that for instance saves only (create, save, and
  # save(validate: false)); see below for class-level inserts. One later
  # update may record the review, and only from the status stored in the
  # database: an in-memory "pending" on an already reviewed row is refused.
  # No other update and no delete is allowed; update_columns and delete raise.
  # One candidate per field per document (a unique index). Nothing here
  # writes back to the referral.
  #
  # Not enforced at the database: class-level insert/insert_all/upsert/
  # upsert_all skip callbacks and validations and can create a row that is
  # already accepted, corrected, or rejected with review metadata (the
  # database checks require only a consistent shape), and relation-level
  # update_all/delete_all can still rewrite or remove a row. Refusing those
  # needs a trigger, which schema.rb cannot carry (see the PR's open points).
  class ExtractionCandidate < ::ActiveRecord::Base
    self.table_name = "corvid_extraction_candidates"

    include TenantScoped

    # Same sets as the corvid_extraction_cand_* check constraints.
    DOCUMENT_KINDS = %w[prc_authorization invoice].freeze
    AUTHORIZATION_FIELDS = %w[
      authorization_number service_from_on service_to_on authorized_amount vendor_identifier
    ].freeze
    INVOICE_FIELDS = %w[
      invoice_number authorization_number service_from_on service_to_on billed_amount vendor_identifier
    ].freeze
    FIELDS_BY_KIND = {
      "prc_authorization" => AUTHORIZATION_FIELDS,
      "invoice" => INVOICE_FIELDS
    }.freeze
    REVIEWED_STATUSES = %w[accepted corrected rejected].freeze
    WRITE_BACK_STATUSES = %w[accepted corrected].freeze
    STATUSES = ([ "pending" ] + REVIEWED_STATUSES).freeze
    REJECTION_REASONS = %w[wrong_value not_in_document illegible wrong_document].freeze
    # Largest value the integer page and span columns hold. A larger value
    # is a validation error, not a range error at save.
    INTEGER_MAX = 2_147_483_647

    REVIEW_ATTRIBUTES = %w[
      status reviewed_by_identifier reviewed_at corrected_value_token rejection_reason updated_at
    ].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    validates :document_kind, inclusion: { in: DOCUMENT_KINDS }
    validates :status, inclusion: { in: STATUSES }
    validates :rejection_reason, inclusion: { in: REJECTION_REASONS }, allow_nil: true
    # A short plain code, so an extractor cannot put document text at rest
    # through the one extractor-supplied string column.
    EXTRACTOR_VERSION_FORMAT = /\A[A-Za-z0-9._:-]{1,64}\z/

    # Tokens and the reviewer identifier are opaque codes (ADR 0003): no
    # spaces, so a sentence of document text is refused rather than stored
    # in a token column. This narrows, but cannot prove, opacity.
    TOKEN_FORMAT = /\A[A-Za-z0-9_.:@-]{1,255}\z/

    validates :document_token, :value_token, :extractor_version, presence: true
    validate :tokens_are_codes
    validate :extractor_version_is_code
    validates :reviewed_by_identifier, :corrected_value_token, presence: true, allow_nil: true
    validate :field_allowed_for_document_kind
    validate :prc_referral_in_same_tenant
    validate :created_pending, on: :create
    validate :review_fields_match_status
    validate :source_page_consistent
    validate :span_pair_consistent
    validate :confidence_consistent

    scope :pending, -> { where(status: "pending") }
    scope :reviewed, -> { where(status: REVIEWED_STATUSES) }
    scope :accepted_for_write_back, -> { where(status: WRITE_BACK_STATUSES) }

    # Accepted keeps the extracted token. Corrected keeps the reviewer's
    # token. Pending, rejected, and a blank token have no effective value.
    #
    # Answers only from saved state: a new record or an object with unsaved
    # changes (a refused review, say) has no effective value, whatever its
    # in-memory status.
    #
    # The answer is read from the stored row on every call, so neither a
    # review the caller's transaction rolled back nor cleared dirty state
    # can produce a value. A missing row has no value.
    def effective_value_token
      return if new_record? || id.nil? || has_changes_to_save?

      stored_status, stored_value, stored_corrected = self.class.unscoped
        .where(id: id, tenant_identifier: tenant_identifier)
        .pick(:status, :value_token, :corrected_value_token)
      token =
        case stored_status
        when "accepted" then stored_value
        when "corrected" then stored_corrected
        end
      token if token.is_a?(String) && !token.strip.empty?
    end

    before_create :created_pending_only
    before_update :single_review_only
    before_destroy { throw(:abort) }

    # Writes that skip callbacks would skip the single-review rule, so the
    # instance-level ones are refused outright. update_column goes through
    # update_columns. Relation-level update_all and delete_all are not
    # covered here; see the class comment.
    def update_columns(*)
      raise ActiveRecord::ReadOnlyRecord, "#{self.class.name} is changed only by its single review"
    end

    def delete
      raise ActiveRecord::ReadOnlyRecord, "#{self.class.name} cannot be deleted"
    end

    # touch and the counter writers skip callbacks and validations too.
    def touch(*, **)
      raise ActiveRecord::ReadOnlyRecord, "#{self.class.name} is changed only by its single review"
    end

    def increment!(*, **)
      raise ActiveRecord::ReadOnlyRecord, "#{self.class.name} is changed only by its single review"
    end

    def decrement!(*, **)
      raise ActiveRecord::ReadOnlyRecord, "#{self.class.name} is changed only by its single review"
    end

    private

    def tokens_are_codes
      %i[document_token value_token corrected_value_token reviewed_by_identifier].each do |name|
        raw = public_send(name)
        next if raw.blank?
        next if raw.instance_of?(String) && raw.match?(TOKEN_FORMAT)

        errors.add(name, "must be an opaque code without spaces")
      end
    end

    def extractor_version_is_code
      raw = extractor_version_before_type_cast
      return if raw.nil? || (raw.instance_of?(String) && raw.match?(EXTRACTOR_VERSION_FORMAT))

      errors.add(:extractor_version, "must be a short code of letters, digits and . _ : -")
    end

    def field_allowed_for_document_kind
      allowed = FIELDS_BY_KIND[document_kind]
      return if allowed&.include?(field)

      errors.add(:field, "is not an allowed field for the document kind")
    end

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier
      return if prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end

    def created_pending
      return if status == "pending"

      errors.add(:status, "must be pending")
    end

    def review_fields_match_status
      case status
      when "pending" then pending_has_no_review
      when "accepted" then accepted_review_only
      when "corrected" then corrected_review_only
      when "rejected" then rejected_review_only
      end
    end

    def pending_has_no_review
      errors.add(:reviewed_by_identifier, "must be blank") if reviewed_by_identifier.present?
      errors.add(:reviewed_at, "must be blank") if reviewed_at.present?
      errors.add(:corrected_value_token, "must be blank") if corrected_value_token.present?
      errors.add(:rejection_reason, "must be blank") if rejection_reason.present?
    end

    def accepted_review_only
      require_reviewer
      errors.add(:corrected_value_token, "must be blank") if corrected_value_token.present?
      errors.add(:rejection_reason, "must be blank") if rejection_reason.present?
    end

    def corrected_review_only
      require_reviewer
      errors.add(:corrected_value_token, "can't be blank") if corrected_value_token.blank?
      errors.add(:rejection_reason, "must be blank") if rejection_reason.present?
    end

    def rejected_review_only
      require_reviewer
      errors.add(:corrected_value_token, "must be blank") if corrected_value_token.present?
      errors.add(:rejection_reason, "can't be blank") if rejection_reason.blank?
    end

    def require_reviewer
      errors.add(:reviewed_by_identifier, "can't be blank") if reviewed_by_identifier.blank?
      errors.add(:reviewed_at, "can't be blank") if reviewed_at.blank?
    end

    def source_page_consistent
      raw = source_page_before_type_cast
      return if raw.nil?

      page = integer_from(:source_page, raw)
      return if page&.>=(1)

      errors.add(:source_page, "must be an integer of at least 1")
    end

    def span_pair_consistent
      start_raw = span_start_before_type_cast
      end_raw = span_end_before_type_cast
      return if start_raw.nil? && end_raw.nil?
      return if ordered_span?(integer_from(:span_start, start_raw), integer_from(:span_end, end_raw))

      errors.add(:span_start, "must be an integer paired with span_end, starting before the end")
      errors.add(:span_end, "must be an integer paired with span_start, ending after the start")
    end

    def ordered_span?(start_at, end_at)
      !start_at.nil? && !end_at.nil? && start_at >= 0 && start_at < end_at
    end

    def confidence_consistent
      raw = confidence_before_type_cast
      return if raw.nil?

      number = number_from(:confidence, raw)
      return if number && number >= 0 && number <= 1

      errors.add(:confidence, "must be a number from 0 to 1")
    end

    # Assigned input must be an Integer. A loaded row may hand the integer
    # back as text; an unchanged cast Integer is the stored value, not a new
    # assignment.
    def integer_from(attribute, raw)
      return in_column_range(raw) if raw.instance_of?(Integer)
      return if will_save_change_to_attribute?(attribute)

      cast = public_send(attribute)
      in_column_range(cast) if cast.instance_of?(Integer)
    end

    def in_column_range(value)
      value if value.abs <= INTEGER_MAX
    end

    def number_from(attribute, raw)
      return raw if finite_number?(raw)
      return if will_save_change_to_attribute?(attribute)

      cast = public_send(attribute)
      cast if finite_number?(cast)
    end

    def finite_number?(value)
      value.is_a?(Numeric) && !value.is_a?(Complex) && value.respond_to?(:finite?) && value.finite?
    end

    # created_pending is skipped by save(validate: false). A create is still
    # refused unless the row is pending and carries no review metadata.
    def created_pending_only
      throw(:abort) unless status == "pending" && review_metadata_blank?
    end

    def review_metadata_blank?
      reviewed_by_identifier.nil? && reviewed_at.nil? &&
        corrected_value_token.nil? && rejection_reason.nil?
    end

    # The stored status is read from the row under FOR UPDATE inside the
    # save's transaction, not from status_in_database, which is only the
    # value this object was loaded with: a stale copy loaded while the row
    # was pending must not overwrite a review recorded since. The lock is
    # held until the save commits, so two concurrent reviews serialize and
    # the second sees the first's status. A missing row is not pending.
    def single_review_only
      names = changes_to_save.keys.map(&:to_s)
      return if names.empty?
      throw(:abort) unless REVIEWED_STATUSES.include?(status) && (names - REVIEW_ATTRIBUTES).empty?

      stored = self.class.unscoped.where(id: id).lock.pick(:status)
      throw(:abort) unless stored == "pending"
    end
  end
end
