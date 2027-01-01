# frozen_string_literal: true

module Corvid
  # A practitioner a tenant may refer to. specialty_code and accepts_ihs_chs
  # are nil when unknown, and nil is never a match.
  class NetworkProvider < Corvid::ApplicationRecord
    self.table_name = "corvid_network_providers"

    include TenantScoped

    has_many :referral_addresses, dependent: :restrict_with_error, class_name: "Corvid::ReferralAddress"
    has_many :provider_portal_events, dependent: :restrict_with_error, class_name: "Corvid::ProviderPortalEvent"

    # POSIX [[:space:]], including tab and Unicode spaces. String#strip in
    # this Ruby is limited to ASCII whitespace, so a value of only those
    # characters would otherwise be stored as a known code. A String that
    # is not already UTF-8 is reinterpreted as UTF-8, not transcoded, so
    # [[:space:]] sees those characters. Invalid UTF-8 returns nil.
    SURROUNDING_WHITESPACE = /\A[[:space:]]+|[[:space:]]+\z/

    def self.normalize_code(value)
      value = value.dup.force_encoding(Encoding::UTF_8) unless value.encoding == Encoding::UTF_8
      return nil unless value.valid_encoding?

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
    # blank and fails presence. Invalid UTF-8 is left unchanged and recorded
    # here; later validators are skipped because they raise on those bytes.
    def strip_codes
      invalid_utf8 = false
      %i[specialty_code practitioner_identifier].each do |attribute|
        value = public_send(attribute)
        next unless value.is_a?(String)

        normalized = self.class.normalize_code(value)
        if normalized.nil?
          errors.add(attribute, "is not valid UTF-8")
          invalid_utf8 = true
        else
          public_send(:"#{attribute}=", normalized)
        end
      end
      throw :abort if invalid_utf8
    end
  end
end
