# frozen_string_literal: true

module Corvid
  # One parsed 271 eligibility response, stored as a vault token for the
  # response body. Append-only on the model API. For a persisted row, save,
  # update, destroy, delete, increment!, decrement!, and toggle! raise
  # ActiveRecord::ReadOnlyRecord. Class-level delete and update_counters
  # always raise ActiveRecord::ReadOnlyRecord. The tenant and raw-time
  # checks also hold under save(validate: false) via a before_create guard.
  # Bulk relation SQL (insert_all, upsert_all, update_all, delete_all)
  # remains unguarded. A later response is a new row.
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
    validate :identifiers_are_strict
    # New records, in any validation context. The stored tenant must be the
    # tenant on the context. Compared the same way FmapDetermination refuses
    # a correction outside its own tenant.
    validate :tenant_identifier_matches_current_context, if: :new_record?
    validate :responded_at_is_a_time, if: :new_record?
    validate :responded_at_not_after_current_time
    before_create :refuse_unguarded_create

    class << self
      def acceptable_response_token?(value)
        return false unless value.is_a?(String)
        return false unless value.length.between?(1, RESPONSE_TOKEN_MAXIMUM)

        RESPONSE_TOKEN_FORMAT.match?(value)
      end

      # Shared with EligibilityResponseCache. A non-blank String with no
      # leading or trailing whitespace. String#strip leaves Unicode
      # whitespace in place, so a POSIX space at either end is rejected too.
      def acceptable_identifier?(value)
        return false unless value.is_a?(String)
        return false if value.empty?
        return false unless value == value.strip
        return false if value.match?(/\A[[:space:]]|[[:space:]]\z/)

        true
      end

      # There is no legitimate caller. Relation#delete_all stays available
      # for test cleanup and is not guarded.
      def delete(_id_or_ids)
        raise ActiveRecord::ReadOnlyRecord, "#{name} is marked as readonly"
      end

      # There is no legitimate caller. Relation#update_counters calls
      # update_all and stays unguarded, like delete_all.
      def update_counters(_id, _counters)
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
      return if same_tenant_as_current_context?

      errors.add(:tenant_identifier, "must equal the current tenant")
    end

    # New records, in any validation context. The value before cast must
    # already be a Time or ActiveSupport::TimeWithZone. A loaded row's
    # before-cast value is the database string, and a persisted row is
    # readonly, so this is not applied on update.
    def responded_at_is_a_time
      return if time_input?(responded_at_before_type_cast)

      errors.add(:responded_at, "must be a time")
    end

    # save(validate: false) skips the new-record validations. The insert
    # still stops when the tenant is missing or not the current tenant,
    # or when responded_at before cast is not a time. Bulk SQL never
    # runs this callback.
    def refuse_unguarded_create
      tenant_ok = tenant_guarded_for_create?
      time_ok = time_input?(responded_at_before_type_cast)
      errors.add(:tenant_identifier, "must equal the current tenant") unless tenant_ok
      errors.add(:responded_at, "must be a time") unless time_ok
      throw :abort unless tenant_ok && time_ok
    end

    def same_tenant_as_current_context?
      tenant_identifier == Corvid::TenantContext.current_tenant_identifier
    end

    # Nil on either side is not a match. Presence does not run under
    # save(validate: false), so a missing tenant must not be inserted.
    def tenant_guarded_for_create?
      current = Corvid::TenantContext.current_tenant_identifier
      return false if tenant_identifier.nil? || current.nil?

      same_tenant_as_current_context?
    end

    # The cast value must be a finite time not after Time.current.
    # PostgreSQL turns the timestamp "infinity" into a Float, which presence
    # treats as present and which cannot be compared with Time.current.
    def responded_at_not_after_current_time
      return if errors.added?(:responded_at, "must be a time")

      moment = responded_at
      unless time_input?(moment)
        errors.add(:responded_at, "must be a time")
        return
      end
      return if moment <= Time.current

      errors.add(:responded_at, "must not be after the current time")
    end

    def time_input?(value)
      value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)
    end

    # Checked on the value before cast so an Integer or other non-string
    # cannot be stored as its coerced text. Blank values are left to presence.
    def response_token_is_strict
      raw = response_token_before_type_cast
      return if raw.nil? || (raw.is_a?(String) && raw.blank?)
      return if self.class.acceptable_response_token?(raw)

      errors.add(:response_token, "must be a 1..#{RESPONSE_TOKEN_MAXIMUM} character vault token")
    end

    # Before cast, so an Array, a number, or a padded String cannot be stored
    # as its coerced text. facility_identifier may be absent; a blank string
    # may not.
    def identifiers_are_strict
      strict_identifier(:member_identifier)
      strict_identifier(:payer_identifier)
      strict_facility_identifier
    end

    def strict_facility_identifier
      return if read_attribute_before_type_cast(:facility_identifier).nil?

      strict_identifier(:facility_identifier)
    end

    def strict_identifier(attribute)
      raw = read_attribute_before_type_cast(attribute)
      return if self.class.acceptable_identifier?(raw)

      errors.add(attribute, "must be a non-blank String with no leading or trailing whitespace")
    end
  end
end
