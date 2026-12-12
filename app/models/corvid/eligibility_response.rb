# frozen_string_literal: true

module Corvid
  # One parsed 271 eligibility response, stored as a vault token for the
  # response body. Append-only on the model API. For a persisted row, save,
  # update, destroy, delete, increment!, decrement!, and toggle! raise
  # ActiveRecord::ReadOnlyRecord. Class-level delete always raises
  # ActiveRecord::ReadOnlyRecord. Bulk relation SQL (delete_all,
  # update_all, insert_all, upsert_all) is not guarded. A later response is
  # a new row.
  #
  # The engine does not store the 271 body. member_identifier is filtered
  # from inspect.
  class EligibilityResponse < ::ActiveRecord::Base
    self.table_name = "corvid_eligibility_responses"

    include TenantScoped

    self.filter_attributes += [ :member_identifier ]

    # 1..255 characters. Starts with an alphanumeric. The rest may include
    # underscore, dot, colon, and hyphen. No whitespace and no X12 delimiters.
    RESPONSE_TOKEN_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9_.:-]*\z/
    RESPONSE_TOKEN_MAXIMUM = 255

    validates :member_identifier, :payer_identifier, :response_token, :responded_at, presence: true
    validate :response_token_is_strict
    # The stored tenant must be the tenant on the context. Compared the same
    # way FmapDetermination refuses a correction outside its own tenant.
    validate :tenant_identifier_matches_current_context, on: :create
    validate :responded_at_not_after_current_time

    class << self
      def acceptable_response_token?(value)
        return false unless value.is_a?(String)
        return false unless value.length.between?(1, RESPONSE_TOKEN_MAXIMUM)

        RESPONSE_TOKEN_FORMAT.match?(value)
      end

      # There is no legitimate caller. Relation#delete_all stays available
      # for test cleanup and is not guarded.
      def delete(_id_or_ids)
        raise ActiveRecord::ReadOnlyRecord, "#{name} is marked as readonly"
      end
    end

    def readonly?
      persisted? || super
    end

    def delete
      raise_readonly_record! if persisted?
      super
    end

    def increment!(attribute, by = 1, touch: nil)
      raise_readonly_record! if persisted?
      super
    end

    def decrement!(attribute, by = 1, touch: nil)
      raise_readonly_record! if persisted?
      super
    end

    def toggle!(attribute)
      raise_readonly_record! if persisted?
      super
    end

    private

    def raise_readonly_record!
      raise ActiveRecord::ReadOnlyRecord, "#{self.class} is marked as readonly"
    end

    def tenant_identifier_matches_current_context
      return if tenant_identifier == Corvid::TenantContext.current_tenant_identifier

      errors.add(:tenant_identifier, "must equal the current tenant")
    end

    def responded_at_not_after_current_time
      moment = responded_at
      return unless moment.is_a?(Time) || moment.is_a?(ActiveSupport::TimeWithZone)
      return if moment <= Time.current

      errors.add(:responded_at, "must not be after the current time")
    end

    # Checked on the value before cast so an Integer or other non-string
    # cannot be stored as its coerced text. Blank values are left to presence.
    def response_token_is_strict
      raw = response_token_before_type_cast
      return if raw.nil? || (raw.is_a?(String) && raw.blank?)
      return if self.class.acceptable_response_token?(raw)

      errors.add(:response_token, "must be a 1..#{RESPONSE_TOKEN_MAXIMUM} character vault token")
    end
  end
end
