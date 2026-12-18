# frozen_string_literal: true

module Corvid
  # Who sponsors the premium of one coverage, for one tenant (corvid#925).
  # Corvid has no local Coverage table, so coverage_identifier is opaque
  # and there is at most one row per (tenant, coverage).
  #
  # Missing data fails closed. A nil premium_amount_cents means the amount
  # is unknown: premium_amount is nil, never Money zero, and
  # premium_amount_known? is false. A nil premium_paid_through means the
  # paid-through day is unknown: premium_status is :could_not_determine,
  # never :paid_through and never :lapsed. :lapsed is a determination
  # (the day is known and has passed), not a stand-in for missing data. A
  # missing row is not a row: for_coverage returns nil, nothing recorded.
  #
  # The premium is integer cents (ADR 0004) and is never coerced. A Float,
  # a String, a BigDecimal, a Rational, true, or any other non-Integer is
  # a validation error rather than truncated or parsed. There is no dollar
  # setter. The amount must be 0 to MAX_PREMIUM_AMOUNT_CENTS.
  #
  # premium_paid_through accepts a Date on the default reform (Date::ITALY)
  # with no fractional day, or an ISO-8601 calendar date (YYYY-MM-DD) that
  # Date.valid_civil? accepts. A Time, a DateTime, a locale date, an
  # impossible day, or any other value is a validation error rather than
  # stored as a blank or a guess. It must fall on 2000-01-01 or later and
  # not more than two years after today.
  #
  # sponsor_type is one of SPONSOR_TYPES, exactly as written. A self
  # sponsorship names no sponsoring organization. A tribal sponsorship
  # must name one. Employer and federal sponsorships may leave it unknown
  # (nil). Every identifier that is present, the tenant included, must be
  # a valid UTF-8 String that is not blank under Unicode whitespace, has
  # no leading or trailing Unicode whitespace (U+00A0, U+2003, U+FEFF and
  # the like), and contains no control or format character (NUL
  # included); a number, a symbol, an array, or a padded value is
  # refused, not cast into an identifier.
  #
  # tenant_identifier must equal the current tenant context, so a row
  # cannot be written into another tenant, and it never changes once the
  # row is saved. currency_iso never changes once the row is saved
  # either (ADR 0004): the stored cents keep the currency they were
  # written in.
  #
  # This model is a record only. Nothing in eligibility, PRC, payment, or
  # alternate-resource code reads it in this slice.
  class CoverageSponsorship < ::ActiveRecord::Base
    self.table_name = "corvid_coverage_sponsorships"

    include TenantScoped
    include CurrencyImmutable

    # Same set as corvid_coverage_sponsorships_sponsor_type_check.
    SPONSOR_TYPES = %w[tribal self employer federal].freeze

    # Every value premium_status can return.
    PREMIUM_STATUSES = %i[paid_through lapsed could_not_determine].freeze

    # Fifty thousand dollars a month. Same bound as
    # corvid_coverage_sponsorships_premium_amount_cents_check.
    MAX_PREMIUM_AMOUNT_CENTS = 5_000_000

    # The earliest premium_paid_through accepted. An earlier value is a
    # mistyped or mis-parsed date.
    EARLIEST_ON = ::Date.new(2000, 1, 1).freeze

    # The only string form accepted for a date. Other forms are ambiguous,
    # and an impossible day must not roll forward into a real date.
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/

    # An upper-case ISO 4217 shape. Money::Currency.find ignores case, so
    # the shape is checked first.
    CURRENCY_ISO = /\A[A-Z]{3}\z/

    # Characters that pad or hide an identifier: Unicode whitespace plus
    # the zero-width and byte-order marks Ruby does not count as space.
    EDGE_PADDING = /[[:space:]\u180E\u200B-\u200D\u2060\uFEFF]/

    # Control (Cc) and format (Cf) characters, NUL included. None belongs
    # anywhere in an opaque identifier.
    HIDDEN_CHARACTER = /[\p{Cc}\p{Cf}]/

    # inspect reads this model's filter. SQL bind logging reads
    # ActiveRecord::Base.filter_attributes, registered at boot by the
    # engine with this same name.
    FILTERED_ATTRIBUTES = %w[patient_identifier coverage_identifier].freeze
    self.filter_attributes |= FILTERED_ATTRIBUTES

    validate :tenant_identifier_is_the_context_tenant
    validate :tenant_identifier_unchanged_after_persisted
    validate :patient_identifier_is_a_trimmed_string
    validate :coverage_identifier_is_a_trimmed_string
    validate :facility_identifier_not_blank
    validate :sponsor_type_is_a_known_code
    validate :sponsoring_organization_identifier_matches_sponsor_type
    validate :premium_amount_cents_is_an_integer_in_range
    validate :currency_iso_is_a_known_code
    validate :premium_paid_through_parseable
    validate :premium_paid_through_in_range
    # The uniqueness query runs only once both keys are identifiers, so a
    # NUL or a bad byte is a validation error above, never an exception
    # from the database driver.
    validates :coverage_identifier, uniqueness: { scope: :tenant_identifier }, if: :uniqueness_keys_are_identifiers?

    # The tenant's row for one coverage, or nil when none is recorded. Nil
    # is "nothing recorded", not "unsponsored". The query goes through the
    # default scope, so a missing tenant context raises and a tenant other
    # than the current context finds nothing. Both arguments must be
    # trimmed identifiers (see trimmed_identifier?); anything else raises
    # ArgumentError with a fixed message that omits the caller's value.
    def self.for_coverage(tenant_identifier:, coverage_identifier:)
      raise ArgumentError, "tenant_identifier must be a non-blank String" unless trimmed_identifier?(tenant_identifier)
      raise ArgumentError, "coverage_identifier must be a non-blank String" unless trimmed_identifier?(coverage_identifier)

      where(tenant_identifier: tenant_identifier, coverage_identifier: coverage_identifier).first
    end

    # A Date on the default reform (Date::ITALY) with no fractional day,
    # or a real ISO calendar date. Anything else is nil so callers refuse
    # it instead of guessing.
    def self.calendar_date(value)
      return value if value.instance_of?(::Date) && value.start == ::Date::ITALY && value.day_fraction.zero?
      return iso_calendar_date(value) if value.is_a?(::String)

      nil
    end

    # The premium as Money, or nil when the amount is unknown or is not an
    # accepted amount in an accepted currency. Never Money zero for
    # unknown.
    def premium_amount
      cents = accepted_premium_amount_cents
      currency = accepted_currency_iso
      return if cents.nil? || currency.nil?

      ::Money.new(cents, currency)
    end

    def premium_amount_known?
      !premium_amount.nil?
    end

    # :paid_through when the premium is paid through as_of or later,
    # :lapsed when the paid-through day is known and before as_of, and
    # :could_not_determine when the paid-through day is unknown or not an
    # accepted date. as_of must be a Date (not a DateTime, a Time, or a
    # String); anything else raises ArgumentError with a fixed message.
    def premium_status(as_of:)
      raise ArgumentError, "as_of must be a Date" unless as_of.instance_of?(::Date)

      paid_through = accepted_premium_paid_through
      return :could_not_determine if paid_through.nil?

      paid_through >= as_of ? :paid_through : :lapsed
    end

    # A valid UTF-8 (or ASCII-only) String that is not empty, starts and
    # ends with no Unicode whitespace or zero-width mark, and contains no
    # control or format character. A number, a symbol, an array, a padded
    # value, or a String in another encoding is not an identifier.
    def self.trimmed_identifier?(value)
      return false unless value.instance_of?(::String) && !value.empty?
      return false unless value.valid_encoding?
      return false unless value.encoding == ::Encoding::UTF_8 || value.ascii_only?

      text = value.encode(::Encoding::UTF_8)
      return false if HIDDEN_CHARACTER.match?(text)

      !EDGE_PADDING.match?(text[0]) && !EDGE_PADDING.match?(text[-1])
    end

    class << self
      private

      def iso_calendar_date(value)
        match = ISO_DATE.match(value)
        return if match.nil?

        year = match[:year].to_i
        month = match[:month].to_i
        day = match[:day].to_i
        return unless ::Date.valid_civil?(year, month, day)

        ::Date.new(year, month, day)
      end
    end

    private

    # A row belongs to the tenant whose context wrote it. The default
    # scope already refuses to build without a context; a row naming any
    # other tenant is refused rather than written across tenants.
    def tenant_identifier_is_the_context_tenant
      raw = tenant_identifier_before_type_cast
      unless self.class.trimmed_identifier?(raw)
        errors.add(:tenant_identifier, "must be a non-blank String with no surrounding spaces")
        return
      end

      context = Corvid::TenantContext.current_tenant_identifier
      return if context.nil? || raw == context

      errors.add(:tenant_identifier, "must be the current tenant")
    end

    def tenant_identifier_unchanged_after_persisted
      return unless persisted? && tenant_identifier_changed?

      errors.add(:tenant_identifier, "is immutable once a row is persisted")
    end

    def uniqueness_keys_are_identifiers?
      self.class.trimmed_identifier?(tenant_identifier_before_type_cast) &&
        self.class.trimmed_identifier?(coverage_identifier_before_type_cast)
    end

    # Identifiers are read before the string column casts a number, a
    # symbol, or an array into text.
    def patient_identifier_is_a_trimmed_string
      return if self.class.trimmed_identifier?(patient_identifier_before_type_cast)

      errors.add(:patient_identifier, "must be a non-blank String with no surrounding spaces")
    end

    def coverage_identifier_is_a_trimmed_string
      return if self.class.trimmed_identifier?(coverage_identifier_before_type_cast)

      errors.add(:coverage_identifier, "must be a non-blank String with no surrounding spaces")
    end

    # Nil means unassigned. Anything else must be a trimmed non-blank String.
    def facility_identifier_not_blank
      raw = facility_identifier_before_type_cast
      return if raw.nil? || self.class.trimmed_identifier?(raw)

      errors.add(:facility_identifier, "can't be blank")
    end

    # Exactly one of SPONSOR_TYPES, as a String. A Symbol is refused
    # rather than cast.
    def sponsor_type_is_a_known_code
      raw = sponsor_type_before_type_cast
      return if raw.instance_of?(::String) && SPONSOR_TYPES.include?(raw)

      errors.add(:sponsor_type, "is not included in the list")
    end

    def sponsoring_organization_identifier_matches_sponsor_type
      raw = sponsoring_organization_identifier_before_type_cast
      type = sponsor_type_before_type_cast

      if type == "self"
        errors.add(:sponsoring_organization_identifier, "must be blank for a self sponsorship") unless raw.nil?
      elsif raw.nil?
        errors.add(:sponsoring_organization_identifier, "is required for a tribal sponsorship") if type == "tribal"
      elsif !self.class.trimmed_identifier?(raw)
        errors.add(:sponsoring_organization_identifier, "must be a non-blank String with no surrounding spaces")
      end
    end

    def premium_amount_cents_is_an_integer_in_range
      raw = premium_amount_cents_before_type_cast
      return if raw.nil? || accepted_premium_amount_cents

      errors.add(:premium_amount_cents, "must be an Integer from 0 to #{MAX_PREMIUM_AMOUNT_CENTS}")
    end

    def currency_iso_is_a_known_code
      return if accepted_currency_iso

      errors.add(:currency_iso, "is not a known ISO 4217 code")
    end

    def premium_paid_through_parseable
      return if premium_paid_through_before_type_cast.nil? || accepted_premium_paid_through

      errors.add(:premium_paid_through, "is not a valid date")
    end

    def premium_paid_through_in_range
      date = accepted_premium_paid_through
      return if date.nil?

      errors.add(:premium_paid_through, "is before 2000-01-01") if date < EARLIEST_ON
      return unless date > ::Date.current + 2.years

      errors.add(:premium_paid_through, "is more than two years after today")
    end

    # The raw value when it is an Integer within range, else nil.
    def accepted_premium_amount_cents
      raw = premium_amount_cents_before_type_cast
      return unless raw.instance_of?(::Integer) && raw.between?(0, MAX_PREMIUM_AMOUNT_CENTS)

      raw if premium_amount_cents == raw
    end

    # The raw value when it is an upper-case code Money knows, else nil.
    def accepted_currency_iso
      raw = currency_iso_before_type_cast
      return unless raw.instance_of?(::String) && CURRENCY_ISO.match?(raw)
      return if ::Money::Currency.find(raw).nil?

      raw
    end

    # The raw value, when it is a calendar date the column will store as
    # that same day. A cast that disagrees with the raw value is refused.
    # A value read from the database is the stored day: the adapter hands
    # it back as a proleptic-Gregorian Date, which names the same civil day
    # as Date::ITALY for every date the floor allows.
    def accepted_premium_paid_through
      return premium_paid_through unless premium_paid_through_came_from_user?

      parsed = self.class.calendar_date(premium_paid_through_before_type_cast)
      return if parsed.nil?

      parsed if premium_paid_through == parsed
    end
  end
end
