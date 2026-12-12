# frozen_string_literal: true

module Corvid
  # corvid#420: a state Medicaid work-reporting or six-month renewal flag
  # recorded for a person. An open flag has cleared_at nil. The flag does
  # not set exemption status; that stays on MedicaidExemptionRecord, and a
  # missing exemption record stays unknown.
  class MedicaidStateFlag < ::ActiveRecord::Base
    self.table_name = "corvid_medicaid_state_flags"

    include TenantScoped

    # Same set as the corvid_medicaid_state_flags_flag_type_check constraint.
    FLAG_TYPES = %w[work_reporting six_month_renewal].freeze

    validates :flag_type, presence: true, inclusion: { in: FLAG_TYPES }
    validates :person_identifier, :flagged_on, :recorded_by_identifier, presence: true

    before_validation :strip_person_identifier

    scope :open, -> { where(cleared_at: nil) }

    # person_identifier and source_token are PHI-bearing. Keep them out of inspect.
    self.filter_attributes += %w[person_identifier source_token]

    private

    # Strings only. Leading and trailing Unicode whitespace is removed, the
    # same set as String#blank? and the person_identifier CHECK. A blank
    # required identifier stays blank so presence validation refuses it.
    # String#strip is not used: it leaves NBSP and ideographic space.
    def strip_person_identifier
      value = person_identifier
      return unless value.is_a?(String)

      self.person_identifier = UnicodeWhitespace.strip_edges(value)
    end
  end
end
