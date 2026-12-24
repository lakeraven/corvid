# frozen_string_literal: true

module Corvid
  # Append-only rows, strict dates, provenance, and a referral row lock on every insert.
  # save validates in its transaction, so the lock holds until commit; valid? alone releases it.
  module AppealRecord
    extend ActiveSupport::Concern

    # The only accepted date string; 02/01/2027 could be day- or month-first.
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/
    # Dates may run one day ahead of the server clock for time zones.
    FUTURE_TOLERANCE_DAYS = 1

    included do
      before_validation :lock_referral_for_insert, on: :create
      validate :referral_denied, on: :create
      before_update { throw(:abort) }
      before_destroy { throw(:abort) }
      after_create_commit :record_provenance
    end

    class_methods do
      # Read fresh under a row lock, through the tenant scope; nil if not found.
      def locked_referral_status(id) = (uncached { Corvid::PrcReferral.where(id: id).lock.pick(:status) } if id)

      # A Date, or a strict YYYY-MM-DD string naming a real calendar day; nil stays nil.
      def parse_date(raw)
        return raw if raw.nil? || (raw.is_a?(::Date) && !raw.is_a?(::DateTime))

        parts = raw.is_a?(::String) && ISO_DATE.match(raw)&.captures&.map(&:to_i)
        raise ArgumentError, "expected a Date or a YYYY-MM-DD string" unless parts && ::Date.valid_civil?(*parts)

        ::Date.new(*parts)
      end
    end

    def readonly? = persisted? || super

    # delete skips callbacks and the readonly check, so refuse it here.
    def delete
      raise ::ActiveRecord::ReadOnlyRecord, "#{self.class.name} is marked as readonly"
    end

    private

    # validate: false must not skip the referral lock or the appeal rules.
    def perform_validations(options = {}) = super(options.merge(validate: true))

    def lock_referral_for_insert
      @referral_status = self.class.locked_referral_status(referral_id_for_lock)
    end

    def referral_denied
      return if @referral_status == "denied"

      errors.add(:base, @referral_status ? "the referral must be denied" : "the referral could not be found")
    end

    def validate_dates(*attrs)
      attrs.each do |attr|
        date = self.class.parse_date(read_attribute_before_type_cast(attr))
        errors.add(attr, "cannot be in the future") if date && date > ::Date.current + FUTURE_TOLERANCE_DAYS
      rescue ArgumentError
        errors.add(attr, "is not a valid date")
      end
    end

    def same_tenant(association)
      other = public_send(association)
      mismatch = other && tenant_identifier && other.tenant_identifier != tenant_identifier
      errors.add(association, "must belong to the same tenant") if mismatch
    end

    def record_provenance
      Corvid.configuration.on_provenance&.call(
        target_type: self.class.name, target_id: id.to_s, activity: "CREATE", recorded: Time.current
      )
    rescue => e
      Rails.logger.error("Provenance hook failed: #{Corvid.sanitize_phi(e.message)}")
    end
  end
end
