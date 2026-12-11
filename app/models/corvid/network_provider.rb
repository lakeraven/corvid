# frozen_string_literal: true

module Corvid
  # A practitioner a tenant may refer to. specialty_code and accepts_ihs_chs
  # are nil when unknown, and nil is never a match.
  class NetworkProvider < ::ActiveRecord::Base
    self.table_name = "corvid_network_providers"

    include TenantScoped

    # POSIX [[:space:]], including tab and Unicode spaces. String#strip in
    # this Ruby is limited to ASCII whitespace, so a value of only those
    # characters would otherwise be stored as a known code.
    SURROUNDING_WHITESPACE = /\A[[:space:]]+|[[:space:]]+\z/

    def self.normalize_code(value)
      value.gsub(SURROUNDING_WHITESPACE, "")
    end

    validates :practitioner_identifier, presence: true,
              uniqueness: { scope: :tenant_identifier }
    validate :accepts_ihs_chs_is_boolean_or_nil
    # A blank string is not unknown. Only nil means the specialty is unknown.
    validates :specialty_code, presence: { allow_nil: true }

    before_validation :strip_codes

    private

    # Boolean columns are cast before an inclusion check, so "unknown",
    # "yes", "true", 1, and 0 would already be true or false. Accept only
    # an uncast true, false, or nil.
    def accepts_ihs_chs_is_boolean_or_nil
      raw = accepts_ihs_chs_before_type_cast
      return if [ true, false, nil ].include?(raw)

      errors.add(:accepts_ihs_chs, "must be true, false, or nil")
    end

    # Nil stays nil. Only Strings are stripped. A whitespace-only value is
    # blank and fails presence.
    def strip_codes
      if specialty_code.is_a?(String)
        self.specialty_code = self.class.normalize_code(specialty_code)
      end
      if practitioner_identifier.is_a?(String)
        self.practitioner_identifier = self.class.normalize_code(practitioner_identifier)
      end
    end
  end
end
