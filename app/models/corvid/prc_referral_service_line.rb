# frozen_string_literal: true

module Corvid
  # One service and date span that a PRC referral asks for or authorizes
  # (corvid#963). Coverage confirmation matches a planned service against
  # these rows, so a line must name a code-shaped service code and an
  # inclusive span whose end is not before its start. The database refuses the same
  # malformed rows through check constraints, so a bulk write cannot widen
  # what a referral is taken to cover.
  #
  # A line belongs to the tenant of its referral. A line whose tenant
  # differs from its referral's is refused rather than silently moved.
  class PrcReferralServiceLine < Corvid::ApplicationRecord
    self.table_name = "corvid_prc_referral_service_lines"

    include TenantScoped
    include ExplicitTenantInsert

    # A code, not text: an upper-case letter or digit, then up to 15 more
    # of those, dots or hyphens. Same shape as the
    # corvid_prc_service_lines_service_code_shape_check constraint.
    SERVICE_CODE_FORMAT = /\A[A-Z0-9][A-Z0-9.\-]{0,15}\z/
    # The only dates a span, a service date or a date of birth may hold. A
    # Date outside them is not a usable date: the database would refuse or
    # overflow on it. Same range as the
    # corvid_prc_service_lines_date_range_check constraint.
    USABLE_DATES = (::Date.new(1900, 1, 1)..::Date.new(2199, 12, 31)).freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    # Stored stripped and upper-cased, so lookups compare like with like.
    # Only ASCII letters are upper-cased: full Unicode case mapping would
    # fold text such as "\u017Fvc963" or "a\u00DF" into an ASCII code, so
    # non-ASCII letters are never folded. A service code is ASCII by
    # definition, so text that is not ASCII (non-ASCII letters, invalid
    # bytes, or an encoding that is not ASCII-compatible) is left as given
    # and refused below as not a service code.
    normalizes :service_code, with: ->(code) { ascii_text?(code) ? code.strip.upcase(:ascii) : code }

    validate :service_code_present_and_shaped
    validates :service_from, presence: true, inclusion: { in: USABLE_DATES, allow_nil: true }
    validates :service_through, presence: true, inclusion: { in: USABLE_DATES, allow_nil: true }
    validate :span_not_reversed
    validate :tenant_matches_referral

    # True when the value is a String in the SERVICE_CODE_FORMAT shape.
    # Text that is not ASCII (non-ASCII letters, invalid bytes, or an
    # encoding that is not ASCII-compatible, such as UTF-16, UTF-32,
    # ISO-2022-JP or IBM037) is not a code and never raises here.
    def self.service_code?(value)
      ascii_text?(value) && SERVICE_CODE_FORMAT.match?(value)
    end

    # True when the value is a Date (not a DateTime) within USABLE_DATES.
    def self.usable_date?(value)
      value.instance_of?(::Date) && USABLE_DATES.cover?(value)
    end

    # True for a String of ASCII characters in an ASCII-compatible encoding,
    # which strip, upcase and the format regexp read without raising. Any
    # other text is not a service code (nor a whitespace-only blank), and
    # `valid_encoding?` is not trusted: some transcoded strings (Big5-HKSCS,
    # Big5-UAO, CP950, CP951) report valid yet make strip raise.
    # ascii_compatible? comes first so ascii_only? is never asked of
    # UTF-16 or UTF-32 text.
    def self.ascii_text?(value)
      value.is_a?(String) && value.encoding.ascii_compatible? && value.ascii_only?
    end

    private

    # Presence and shape in one place: `presence:` would raise on text that
    # is not ASCII instead of refusing it. Such text is not blank: it is
    # refused as not a service code.
    def service_code_present_and_shaped
      code = service_code
      if code.nil? || (self.class.ascii_text?(code) && code.strip.empty?)
        errors.add(:service_code, :blank)
      elsif !self.class.service_code?(code)
        errors.add(:service_code, "must be a service code")
      end
    end

    def span_not_reversed
      return if service_from.nil? || service_through.nil?
      return if service_through >= service_from

      errors.add(:service_through, "cannot be before service_from")
    end

    # Absence is not a match: a referral with a blank tenant is refused too.
    def tenant_matches_referral
      return if prc_referral.nil?

      referral_tenant = prc_referral.tenant_identifier
      return if referral_tenant.present? && referral_tenant == tenant_identifier

      errors.add(:tenant_identifier, "must match the referral's tenant")
    end
  end
end
