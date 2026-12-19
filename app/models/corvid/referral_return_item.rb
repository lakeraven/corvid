# frozen_string_literal: true

module Corvid
  # corvid#1004: one order or document an outside provider sends back for a
  # referral: what it is (kind), how it came in (source_channel) and who
  # recorded it. Codes only, so the table adds no free-text PHI surface.
  #
  # The item's status lives in its append-only event trail
  # (Corvid::ReferralReturnItemEvent); the row itself is immutable: update,
  # destroy and update_columns are refused once it is persisted. Items and
  # events are written only through Corvid::ReferralReturnItems.
  #
  # The referral is polymorphic so an item attaches to any known referral
  # class; no PRC state, eligibility or authorization is read or required.
  class ReferralReturnItem < ::ActiveRecord::Base
    self.table_name = "corvid_referral_return_items"

    include TenantScoped

    # Same sets as the corvid_return_items_*_check constraints.
    KINDS = %w[order consult_note result].freeze
    SOURCE_CHANNELS = %w[fax portal fhir staff_entry].freeze
    REFERRAL_TYPES = %w[Corvid::PrcReferral].freeze

    belongs_to :referral, polymorphic: true
    has_many :events, -> { order(:id) }, foreign_key: :referral_return_item_id, inverse_of: :referral_return_item,
                                         dependent: :restrict_with_error, class_name: "Corvid::ReferralReturnItemEvent"

    validates :kind, inclusion: { in: KINDS }
    validates :source_channel, inclusion: { in: SOURCE_CHANNELS }
    validates :referral_type, inclusion: { in: REFERRAL_TYPES }
    validate :recorded_by_identifier_not_blank
    validate :referral_in_same_tenant

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    def update_columns(attributes)
      raise ActiveRecord::ReadOnlyRecord, "#{self.class.name} rows are append-only" if persisted?

      super
    end

    private

    # Blank includes any Unicode whitespace (U+00A0, U+3000).
    def recorded_by_identifier_not_blank
      return unless recorded_by_identifier.nil? || recorded_by_identifier.to_s.match?(/\A[[:space:]]*\z/)

      errors.add(:recorded_by_identifier, :blank)
    end

    def referral_in_same_tenant
      return unless referral && tenant_identifier
      return if referral.tenant_identifier == tenant_identifier

      errors.add(:referral, "must belong to the same tenant")
    end
  end
end
