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
  # An assigned premium_paid_through must be a Date on the default reform
  # (Date::ITALY) with no fractional day, or an ISO-8601 calendar date
  # (YYYY-MM-DD) that Date.valid_civil? accepts. A Time, a DateTime, a
  # locale date, an impossible day, a Hash or multiparameter date, an
  # Array, or any other value is a validation error rather than stored as
  # a blank, a guess, or a day rolled forward. Only a value loaded from
  # the database and unchanged since is trusted as the stored day. The
  # day must fall on 2000-01-01 or later and not more than two years
  # after today; premium_status is :could_not_determine for any day
  # outside that range, a stored one included.
  #
  # sponsor_type is one of SPONSOR_TYPES, exactly as written. A self
  # sponsorship names no sponsoring organization. A tribal sponsorship
  # must name one. Employer and federal sponsorships may leave it unknown
  # (nil). Every identifier that is present (tenant, patient, coverage,
  # facility, sponsoring organization, and the for_coverage arguments) is
  # allowlisted: a String of 1 to 255 printable ASCII characters
  # (U+0021 to U+007E), so no space, no Unicode whitespace, no invisible
  # or control character, and no accented letter in either normal form.
  # A number, a symbol, an array, or anything else is refused, not cast
  # into an identifier, and no error message repeats the value.
  #
  # tenant_identifier must equal the current tenant context, so a row
  # cannot be written into another tenant, and it never changes once the
  # row is saved. currency_iso never changes once the row is saved
  # either (ADR 0004): the stored cents keep the currency they were
  # written in, and premium_amount is nil while a saved row's currency
  # has been changed in memory.
  #
  # Rails writes the cast copy of a String attribute, a separate mutable
  # String from the raw value assigned. Every String attribute is checked
  # on both, and the two must be equal, so a cast copy changed in place
  # after validation is refused rather than written unchecked.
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

    # The only identifier form accepted: 1 to 255 printable ASCII
    # characters with no space. An allowlist, so no Unicode space,
    # invisible filler, control character, or look-alike letter gets in.
    IDENTIFIER = /\A[\x21-\x7E]{1,255}\z/

    # Fixed error text. It never includes the refused value.
    IDENTIFIER_MESSAGE = "must be 1 to 255 printable ASCII characters with no spaces"

    # inspect reads this model's filter. SQL bind logging reads
    # ActiveRecord::Base.filter_attributes, registered at boot by the
    # engine with this same name.
    FILTERED_ATTRIBUTES = %w[patient_identifier coverage_identifier].freeze
    self.filter_attributes |= FILTERED_ATTRIBUTES

    # The column's own Date type, except that a String with a bad byte or
    # an ASCII-incompatible encoding casts to nil instead of raising from
    # the adapter's match. The raw value stays assigned, so
    # premium_paid_through_parseable still refuses it, and save returns
    # false rather than raising when it restores the record's state.
    class EncodingSafeDate < ::SimpleDelegator
      def cast(value)
        return if value.is_a?(::String) && !(value.valid_encoding? && value.ascii_only?)

        super
      end
    end
    decorate_attributes([ :premium_paid_through ]) { |_name, cast_type| EncodingSafeDate.new(cast_type) }

    validate :tenant_identifier_is_the_context_tenant
    validate :tenant_identifier_unchanged_after_persisted
    validate :patient_identifier_is_an_identifier
    validate :coverage_identifier_is_an_identifier
    validate :facility_identifier_is_an_identifier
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
    # identifiers (see identifier?); anything else raises ArgumentError
    # with a fixed message that omits the caller's value.
    def self.for_coverage(tenant_identifier:, coverage_identifier:)
      raise ArgumentError, "tenant_identifier #{IDENTIFIER_MESSAGE}" unless identifier?(tenant_identifier)
      raise ArgumentError, "coverage_identifier #{IDENTIFIER_MESSAGE}" unless identifier?(coverage_identifier)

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
    # A saved row's currency changed in memory is refused on save, so it
    # never denominates the cents.
    def premium_amount
      return if persisted? && currency_iso_changed?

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
    # :could_not_determine when the paid-through day is unknown, not an
    # accepted date, or outside the accepted range (before EARLIEST_ON or
    # more than two years after today), stored or not. as_of must be a
    # Date (not a DateTime, a Time, or a String); anything else raises
    # ArgumentError with a fixed message.
    def premium_status(as_of:)
      raise ArgumentError, "as_of must be a Date" unless as_of.instance_of?(::Date)

      paid_through = accepted_premium_paid_through
      return :could_not_determine if paid_through.nil?
      return :could_not_determine if too_early?(paid_through) || too_late?(paid_through)

      paid_through >= as_of ? :paid_through : :lapsed
    end

    # A String of 1 to 255 printable ASCII characters (see IDENTIFIER).
    # Encoding is checked first so a bad byte or an ASCII-incompatible
    # encoding is false, never an exception from the match.
    def self.identifier?(value)
      return false unless ascii_string?(value)

      IDENTIFIER.match?(value)
    end

    # A String with valid encoding and only ASCII characters, so a regex
    # match on it never raises. False for anything else.
    def self.ascii_string?(value)
      value.instance_of?(::String) && value.valid_encoding? && value.ascii_only?
    end

    class << self
      private

      def iso_calendar_date(value)
        return unless ascii_string?(value)

        match = ISO_DATE.match(value)
        return if match.nil?

        year = match[:year].to_i
        month = match[:month].to_i
        day = match[:day].to_i
        return unless ::Date.valid_civil?(year, month, day)

        ::Date.new(year, month, day)
      end
    end

    # The value the validators inherited from TenantScoped and
    # CurrencyImmutable read. Their presence check calls blank?, which
    # raises on a String with a bad byte, so such a String is handed to
    # them scrubbed. This model's own validators read the raw and cast
    # values and refuse it.
    def read_attribute_for_validation(name)
      value = super
      value.is_a?(::String) && !value.valid_encoding? ? value.scrub : value
    end

    private

    # A row belongs to the tenant whose context wrote it. The default
    # scope already refuses to build without a context; a row naming any
    # other tenant is refused rather than written across tenants.
    def tenant_identifier_is_the_context_tenant
      tenant = accepted_identifier(:tenant_identifier)
      if tenant.nil?
        errors.add(:tenant_identifier, IDENTIFIER_MESSAGE)
        return
      end

      context = Corvid::TenantContext.current_tenant_identifier
      return if context.nil? || tenant == context

      errors.add(:tenant_identifier, "must be the current tenant")
    end

    def tenant_identifier_unchanged_after_persisted
      return unless persisted? && tenant_identifier_changed?

      errors.add(:tenant_identifier, "is immutable once a row is persisted")
    end

    def uniqueness_keys_are_identifiers?
      !accepted_identifier(:tenant_identifier).nil? && !accepted_identifier(:coverage_identifier).nil?
    end

    # The cast String Rails will write, when the raw value assigned is a
    # String and the cast copy still equals it; else nil. Reading the raw
    # value refuses a number, a symbol, or an array the column would cast
    # into text; reading the cast copy refuses one changed in place.
    def written_string(name)
      raw = read_attribute_before_type_cast(name)
      return unless raw.instance_of?(::String)

      cast = _read_attribute(name.to_s)
      cast if cast.instance_of?(::String) && cast == raw
    end

    # The written value when it is an identifier (see identifier?), else nil.
    def accepted_identifier(name)
      value = written_string(name)
      value if self.class.identifier?(value)
    end

    # The written sponsor type when it is one of SPONSOR_TYPES, else nil.
    def accepted_sponsor_type
      value = written_string(:sponsor_type)
      value if SPONSOR_TYPES.include?(value)
    end

    def patient_identifier_is_an_identifier
      return if accepted_identifier(:patient_identifier)

      errors.add(:patient_identifier, IDENTIFIER_MESSAGE)
    end

    def coverage_identifier_is_an_identifier
      return if accepted_identifier(:coverage_identifier)

      errors.add(:coverage_identifier, IDENTIFIER_MESSAGE)
    end

    # Nil means unassigned. Anything else must be an identifier.
    def facility_identifier_is_an_identifier
      return if facility_identifier_before_type_cast.nil? && facility_identifier.nil?
      return if accepted_identifier(:facility_identifier)

      errors.add(:facility_identifier, IDENTIFIER_MESSAGE)
    end

    # Exactly one of SPONSOR_TYPES, as a String. A Symbol is refused
    # rather than cast.
    def sponsor_type_is_a_known_code
      return if accepted_sponsor_type

      errors.add(:sponsor_type, "is not included in the list")
    end

    def sponsoring_organization_identifier_matches_sponsor_type
      absent = sponsoring_organization_identifier_before_type_cast.nil? && sponsoring_organization_identifier.nil?
      type = accepted_sponsor_type

      if type == "self"
        errors.add(:sponsoring_organization_identifier, "must be blank for a self sponsorship") unless absent
      elsif absent
        errors.add(:sponsoring_organization_identifier, "is required for a tribal sponsorship") if type == "tribal"
      elsif accepted_identifier(:sponsoring_organization_identifier).nil?
        errors.add(:sponsoring_organization_identifier, IDENTIFIER_MESSAGE)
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

    # CurrencyImmutable's lookup, run only on a currency accepted above, so
    # a bad byte or an ASCII-incompatible encoding is the error above and
    # never an exception from Money.
    def currency_iso_known_to_money
      super if accepted_currency_iso
    end

    def premium_paid_through_parseable
      return if premium_paid_through_before_type_cast.nil? || accepted_premium_paid_through

      errors.add(:premium_paid_through, "is not a valid date")
    end

    def premium_paid_through_in_range
      date = accepted_premium_paid_through
      return if date.nil?

      errors.add(:premium_paid_through, "is before 2000-01-01") if too_early?(date)
      errors.add(:premium_paid_through, "is more than two years after today") if too_late?(date)
    end

    def too_early?(date)
      date < EARLIEST_ON
    end

    def too_late?(date)
      date > ::Date.current + 2.years
    end

    # The raw value when it is an Integer within range, else nil.
    def accepted_premium_amount_cents
      raw = premium_amount_cents_before_type_cast
      return unless raw.instance_of?(::Integer) && raw.between?(0, MAX_PREMIUM_AMOUNT_CENTS)

      raw if premium_amount_cents == raw
    end

    # The written currency when it is an upper-case code Money knows and
    # equals the raw value assigned, else nil. Encoding is checked before
    # the match.
    def accepted_currency_iso
      currency = written_string(:currency_iso)
      return unless self.class.ascii_string?(currency) && CURRENCY_ISO.match?(currency)
      return if ::Money::Currency.find(currency).nil?

      currency
    end

    # The stored day when the value was loaded from the database and is
    # unchanged since. Otherwise the assigned raw value, when it is a
    # calendar date (see calendar_date) the column will store as that same
    # day; a Hash, a multiparameter date, an Array, or a cast that
    # disagrees with the raw value is refused. came_from_user? alone is not
    # enough: Rails reports a Hash or multiparameter assignment as not
    # from the user, and casts an impossible day in one forward.
    def accepted_premium_paid_through
      return premium_paid_through if premium_paid_through_loaded_from_database?

      parsed = self.class.calendar_date(premium_paid_through_before_type_cast)
      return if parsed.nil?

      parsed if premium_paid_through == parsed
    end

    # A saved row whose day nobody has assigned since it was read or
    # written. The adapter hands a stored day back as an ISO String or a
    # Date (a proleptic-Gregorian Date names the same civil day as
    # Date::ITALY for every date the floor allows); any other raw value
    # was assigned, whatever came_from_user? says.
    def premium_paid_through_loaded_from_database?
      return false unless persisted?
      return false if premium_paid_through_came_from_user? || premium_paid_through_changed?

      raw = premium_paid_through_before_type_cast
      raw.instance_of?(::String) || raw.instance_of?(::Date)
    end
  end
end
