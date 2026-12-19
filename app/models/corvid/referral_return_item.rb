# frozen_string_literal: true

module Corvid
  # corvid#1004: one order or document an outside provider sends back for a
  # referral: what it is (kind), how it came in (source_channel) and who
  # recorded it. Codes only, so the table adds no free-text PHI surface.
  #
  # The item's status lives in its append-only event trail
  # (Corvid::ReferralReturnItemEvent); the row itself is immutable: update,
  # destroy, update_columns, delete, touch, increment! and decrement! are
  # refused once it is persisted. Items and events are written only through
  # Corvid::ReferralReturnItems. The recorder is an opaque ASCII identifier
  # (RECORDER_FORMAT).
  #
  # The referral is polymorphic, but REFERRAL_TYPES (and its check
  # constraint) pins it to Corvid::PrcReferral, which lets referral_id carry
  # a foreign key to corvid_prc_referrals; a second referral class needs a
  # new design. No PRC state, eligibility or authorization is read or
  # required.
  #
  # facility_identifier is the referral's: nil only when the referral's is
  # nil, otherwise the same non-blank, stripped String. The database refuses
  # a blank or padded value but cannot compare across tables, so the read
  # side refuses an item whose facility is not its referral's.
  class ReferralReturnItem < ::ActiveRecord::Base
    self.table_name = "corvid_referral_return_items"

    include TenantScoped

    # Same sets as the corvid_return_items_*_check constraints.
    KINDS = %w[order consult_note result].freeze
    SOURCE_CHANNELS = %w[fax portal fhir staff_entry].freeze
    REFERRAL_TYPES = %w[Corvid::PrcReferral].freeze

    # Same as ReferralReturnItemEvent::ACTOR_FORMAT and the
    # corvid_return_items_recorded_by_format_check constraint.
    RECORDER_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9_.:\-]{0,127}\z/

    belongs_to :referral, polymorphic: true
    has_many :events, -> { order(:id) }, foreign_key: :referral_return_item_id, inverse_of: :referral_return_item,
                                         dependent: :restrict_with_error, class_name: "Corvid::ReferralReturnItemEvent"

    validates :kind, inclusion: { in: KINDS }
    validates :source_channel, inclusion: { in: SOURCE_CHANNELS }
    validates :referral_type, inclusion: { in: REFERRAL_TYPES }
    validate :recorded_by_identifier_format
    validate :referral_in_same_tenant
    validate :facility_identifier_matches_referral

    # True only for an instance of a class named in REFERRAL_TYPES.
    def self.referral?(value)
      REFERRAL_TYPES.include?(value.class.name)
    end

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    def update_columns(attributes)
      refuse_if_persisted!

      super
    end

    def delete
      refuse_if_persisted!

      super
    end

    def touch(*names, time: nil)
      refuse_if_persisted!

      super
    end

    def increment!(attribute, by = 1, touch: nil)
      refuse_if_persisted!

      super
    end

    def decrement!(attribute, by = 1, touch: nil)
      refuse_if_persisted!

      super
    end

    private

    def refuse_if_persisted!
      raise ActiveRecord::ReadOnlyRecord, "#{self.class.name} rows are append-only" if persisted?
    end

    # The raw value must be a String: the cast would turn an Integer into a
    # matching one. Matching a String with invalid encoding raises, so it is
    # checked first.
    def recorded_by_identifier_format
      raw = recorded_by_identifier_before_type_cast
      if raw.nil?
        errors.add(:recorded_by_identifier, :blank)
      elsif !raw.is_a?(::String) || !raw.valid_encoding? || !raw.match?(RECORDER_FORMAT)
        errors.add(:recorded_by_identifier, "must be an opaque ASCII identifier")
      end
    end

    def referral_in_same_tenant
      return unless referral && tenant_identifier
      return if referral.tenant_identifier == tenant_identifier

      errors.add(:referral, "must belong to the same tenant")
    end

    # The raw value must be a String: the cast would turn an Integer into a
    # matching one.
    def facility_identifier_matches_referral
      raw = facility_identifier_before_type_cast
      expected = referral&.facility_identifier
      return if raw.nil? && expected.nil?

      unless raw.instance_of?(::String) && !raw.strip.empty? && raw == raw.strip && raw == expected
        errors.add(:facility_identifier, "must be the referral's facility")
      end
    end
  end
end
