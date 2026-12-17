# frozen_string_literal: true

module Corvid
  # Records an after-hours intake (corvid#329): the structured voicemail a
  # caller leaves outside clinic hours. `tenant:` is required and
  # `facility:` is optional; each is a single scalar. At construction, an
  # omitted `tenant:` keyword, a tenant that is not a String, a facility
  # that is neither nil nor a String, or either one in an encoding other
  # than UTF-8 or US-ASCII, with invalid bytes, or containing any control
  # character (\p{Cc}, such as NUL, a tab or a newline) raises
  # ArgumentError, so a collection can never widen a query into several
  # tenants or facilities. That includes a tenant or facility made only of
  # whitespace and control characters (such as "\n", "\t", " \t " or
  # "\u0005"): the control check runs before the blank check, so such a
  # value is refused, not treated as missing or nil. These checks run in
  # that order: type and encoding, control characters, then blank. When
  # one raises, nothing is recorded (no query, no vault call, no row), and
  # the message never includes the value. Otherwise a nil tenant, or one
  # made only of other blank characters (Unicode whitespace, format
  # characters, invisible fillers; defined below), raises
  # MissingTenantContextError, and TenantContext is never read to fill one
  # in (ADR 0002); a nil facility, or one made only of such blank
  # characters, is stored as nil. The service keeps a frozen plain String
  # copy of each (a String subclass becomes a String), so changing the
  # caller's object later cannot change its scope. The vault is injected
  # (`vault:`, default `Corvid.vault_text_gateway`).
  #
  # `#record(fields)` takes exactly these keys, as symbols or strings:
  # patient_name, date_of_birth, vendor, service_date, callback_number,
  # nature_of_emergency and received_at. Every field is checked before
  # anything is written. A String whose encoding is neither UTF-8 nor
  # US-ASCII, or whose bytes are not valid in its encoding, is `:invalid`
  # for that field: it is never decoded, transcoded or treated as missing,
  # and this is decided before any pattern is applied to it. Otherwise a
  # field that is absent, nil, or a String with nothing left once every
  # blank character is removed is `:missing`. A blank character is Unicode
  # whitespace ([[:space:]]), a format character (\p{Cf}, such as a
  # zero-width space), a control character (\p{Cc}, such as NUL) or one of
  # the invisible fillers U+034F, U+115F, U+1160, U+2800, U+3164 and
  # U+FFA0. A value of the wrong type or form is `:invalid`; a key outside
  # the set is `:unrecognized`; a String key that is not readable UTF-8 or
  # US-ASCII is never converted to a Symbol and is reported as
  # `unrecognized_key: [:unrecognized]`. Any error returns a rejected
  # Result naming every failing field, with no vault call and no row.
  # Nothing is defaulted, guessed or coerced from another type.
  #
  # Leading and trailing blank characters are trimmed from every String
  # before it is stored or parsed.
  #
  # - patient_name, vendor, nature_of_emergency: Strings, stored trimmed.
  # - date_of_birth: an ISO 8601 calendar date (YYYY-MM-DD) or a Date, not
  #   before 1900-01-01 and not after the UTC date of received_at. A Date
  #   (in any calendar, such as Date::JULIAN, or a subclass) is rebuilt as
  #   a plain Gregorian Date from its day number (jd), and that is used for
  #   the bounds, the vault text and the stored value; its own calendar
  #   conversion and text methods are never called.
  # - service_date: same forms, not before date_of_birth (or 1900-01-01) and
  #   at most one day after the UTC date of received_at.
  # - received_at: an ISO 8601 timestamp with a zone (Z or +hh:mm) or a
  #   Time (or TimeWithZone), not before 2000-01-01 UTC and not more than
  #   five minutes ahead of the clock; stored in UTC, and the caller's
  #   object is not changed. A bare date, a zone-less time or a DateTime is
  #   refused because reading it in a zone would be a guess.
  # - callback_number: a String that is a ten-digit North American (NANP)
  #   number whose area code and exchange each start with 2-9, optionally
  #   with a leading 1 or +1 and single space, dot or hyphen separators;
  #   the vault receives the ten digits.
  #
  # Once the fields are valid, a conflicting ambient tenant raises
  # CrossTenantAccessError. The five PHI values then go to the vault under
  # the new intake identifier and only the returned tokens are written
  # (ADR 0003). A vault StoreError propagates and no row is created. A
  # failure part way through can leave the texts already stored in the
  # vault under the intake identifier with no corvid row, the same
  # store-then-write pattern used elsewhere; cleaning those up is out of
  # scope for this slice. No raw value is placed in an exception message or
  # a log.
  #
  # `#find(id)` returns this tenant's intake (and this facility's, when the
  # service has one) or nil. Only an Integer, or a readable String of ASCII
  # digits and nothing else, is looked up; any other id (an Array, a Hash,
  # a signed, padded or non-ASCII String) returns nil without raising or
  # querying, so one call never selects among several rows. It filters by
  # tenant explicitly rather than relying on the TenantScoped default scope.
  class AfterHoursIntakeService
    include ExplicitTenantScope

    # Immutable outcome of #record. errors maps a field (Symbol) to a list
    # of reasons (:missing, :invalid, :unrecognized); it is empty only when
    # the intake was accepted and persisted.
    Result = Data.define(:intake, :errors) do
      def self.accepted(intake)
        new(intake: intake, errors: {}.freeze)
      end

      def self.rejected(errors)
        new(intake: nil, errors: errors.transform_values { |reasons| reasons.dup.freeze }.freeze)
      end

      def accepted?
        !intake.nil? && errors.empty?
      end

      def rejected?
        !accepted?
      end
    end

    FIELDS = %i[
      patient_name date_of_birth vendor service_date callback_number nature_of_emergency received_at
    ].freeze

    TEXT_FIELDS = %i[patient_name vendor nature_of_emergency].freeze

    # Vault kind and token column for each PHI field.
    VAULT_FIELDS = {
      patient_name: { kind: :intake_patient_name, column: :patient_name_token },
      date_of_birth: { kind: :intake_date_of_birth, column: :date_of_birth_token },
      vendor: { kind: :intake_vendor, column: :vendor_token },
      callback_number: { kind: :intake_callback_number, column: :callback_number_token },
      nature_of_emergency: { kind: :intake_nature_of_emergency, column: :emergency_nature_token }
    }.freeze

    # The only string form accepted for a date. Other forms, such as
    # 03/02/2026, are ambiguous between day-first and month-first readings.
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/

    # The only string form accepted for received_at: date, T, time with
    # optional fractional seconds, then Z or an explicit offset. Time fields
    # and the offset are range-checked here; the calendar date is checked
    # separately because a parse would roll 30 February forward.
    ZONED_ISO_TIME = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})
      T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?
      (?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/x

    # A North American (NANP) number: optional 1 or +1, area code (optionally
    # in parentheses), exchange and line, with at most one space, dot or
    # hyphen between groups. The area code and the exchange each start with
    # 2-9. Anything else (an extension, a letter, another country code, a
    # slash) is refused rather than trimmed to ten digits.
    CALLBACK_NUMBER = /\A(?:\+?1[ .-]?)?(?:\([2-9]\d{2}\)|[2-9]\d{2})[ .-]?[2-9]\d{2}[ .-]?\d{4}\z/

    # One blank character: Unicode whitespace, a format character (such as a
    # zero-width space or byte order mark), a control character, or an
    # invisible filler (combining grapheme joiner, Hangul fillers, braille
    # blank, halfwidth Hangul filler).
    BLANK_CLASS = "[[:space:]\\p{Cf}\\p{Cc}\\u034F\\u115F\\u1160\\u2800\\u3164\\uFFA0]"

    # Any blank character.
    BLANK_CHARACTER = Regexp.new(BLANK_CLASS)

    # Any control character; refused anywhere in a tenant or facility.
    CONTROL_CHARACTER = /\p{Cc}/

    # The only String form of an id that #find looks up.
    DIGIT_ID = /\A[0-9]+\z/

    # Blank characters at either end of a String.
    SURROUNDING_BLANK = Regexp.new("\\A#{BLANK_CLASS}+|#{BLANK_CLASS}+\\z")

    # The only String encodings read. Any other is refused, not transcoded.
    READABLE_ENCODINGS = [ Encoding::UTF_8, Encoding::US_ASCII ].freeze

    # The earliest date of birth or service accepted.
    DATE_FLOOR = Date.new(1900, 1, 1).freeze

    # The earliest received_at accepted. Intakes recorded in this system
    # postdate it, so an earlier value is a mistyped or mis-parsed time.
    RECEIVED_AT_FLOOR = Time.utc(2000, 1, 1).freeze

    # How far ahead of the server clock received_at may be, to allow for
    # skew between the recording system and the server.
    FUTURE_TOLERANCE = 5.minutes

    # How many days after received_at's UTC date the service date may fall:
    # a caller in a zone behind UTC can report tomorrow's appointment.
    SERVICE_DATE_LEAD_DAYS = 1

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil, vault: Corvid.vault_text_gateway)
      # Type and encoding first, then control characters (ArgumentError in
      # scope_copy, even for a value made only of whitespace and control
      # characters); only a nil or otherwise blank tenant then reaches
      # MissingTenantContextError in assign_explicit_scope!.
      unless tenant.nil? || scope_string?(tenant)
        raise ArgumentError, "tenant must be a String in UTF-8 or US-ASCII"
      end
      unless facility.nil? || scope_string?(facility)
        raise ArgumentError, "facility must be nil or a String in UTF-8 or US-ASCII"
      end

      assign_explicit_scope!(tenant: scope_copy(tenant, "tenant"), facility: scope_copy(facility, "facility"))
      @vault = vault
    end

    def record(fields)
      values, errors = validate(fields)
      return Result.rejected(errors) unless errors.empty?

      guard_ambient_tenant!
      intake = with_service_tenant { persist!(values) }
      Result.accepted(intake)
    end

    def find(id)
      return unless id.is_a?(::Integer) || digit_id?(id)

      guard_ambient_tenant!
      scope.find_by(id: id)
    end

    private

    attr_reader :vault

    def scope_string?(value)
      value.is_a?(::String) && readable_string?(value)
    end

    # Called with nil or a readable String. Raises ArgumentError (without
    # the value) on any control character, checked before blank, so a value
    # made only of whitespace and control characters raises too; returns
    # nil for nil or an otherwise blank String, else a frozen plain String
    # copy that the caller cannot mutate.
    def scope_copy(value, name)
      return if value.nil?
      raise ArgumentError, "#{name} must not contain a control character" if CONTROL_CHARACTER.match?(value)
      return if missing?(value)

      ::String.new(value).freeze
    end

    # A readable String of ASCII digits only; the encoding is checked before
    # the pattern, so a foreign encoding cannot raise.
    def digit_id?(id)
      id.is_a?(::String) && readable_string?(id) && DIGIT_ID.match?(id)
    end

    def scope
      relation = AfterHoursIntake.unscoped.where(tenant_identifier: tenant)
      relation = relation.where(facility_identifier: facility) if facility
      relation
    end

    # Vault stores happen before the transaction so no database transaction
    # is held open across external calls. A StoreError leaves no row.
    def persist!(values)
      intake_identifier = "ahi_#{SecureRandom.uuid}"
      tokens = VAULT_FIELDS.to_h do |field, spec|
        [ spec[:column], vault.store(case_token: intake_identifier, kind: spec[:kind], text: values.fetch(field)) ]
      end

      AfterHoursIntake.transaction do
        AfterHoursIntake.create!(
          tenant_identifier: tenant,
          facility_identifier: facility,
          intake_identifier: intake_identifier,
          received_at: values.fetch(:received_at),
          service_date: values.fetch(:service_date),
          **tokens
        )
      end
    end

    # Returns [values, errors]. values holds the normalised form of each
    # valid field: trimmed text, ISO date strings for the vault, digits for
    # the callback number, a Date for service_date and a UTC Time for
    # received_at.
    def validate(fields)
      raise ArgumentError, "fields must be a Hash" unless fields.is_a?(::Hash)

      errors = Hash.new { |hash, key| hash[key] = [] }
      raw = normalise_keys(fields, errors)
      values = {}

      received_at = check(:received_at, raw, errors) { |v| parse_received_at(v) }
      received_date = received_at&.utc&.to_date

      TEXT_FIELDS.each do |field|
        text = check(field, raw, errors) { |v| trim(v) if v.is_a?(::String) }
        values[field] = text unless text.nil?
      end

      date_of_birth = check(:date_of_birth, raw, errors) { |v| parse_date_of_birth(v, received_date) }
      service_date = check(:service_date, raw, errors) do |v|
        parse_service_date(v, received_date, date_of_birth)
      end
      callback = check(:callback_number, raw, errors) { |v| parse_callback_number(v) }

      values[:received_at] = received_at
      values[:date_of_birth] = date_of_birth&.iso8601
      values[:service_date] = service_date
      values[:callback_number] = callback

      [ values, errors.to_h ]
    end

    # Symbol and string keys are both accepted. A key outside FIELDS, or a
    # String key that is not readable (never converted to a Symbol), is
    # named as unrecognized; a field given under both a symbol and a string
    # key is ambiguous and refused as invalid.
    def normalise_keys(fields, errors)
      raw = {}
      fields.each do |key, value|
        name = key_name(key)
        if name.nil? || !FIELDS.include?(name)
          errors[name || :unrecognized_key] |= [ :unrecognized ]
        elsif raw.key?(name)
          errors[name] |= [ :invalid ]
        else
          raw[name] = value
        end
      end
      raw
    end

    def key_name(key)
      return key if key.is_a?(::Symbol)

      key.to_sym if key.is_a?(::String) && readable_string?(key)
    end

    # Records :invalid for a String that is not readable (see
    # readable_string?) before any pattern touches it, :missing for an
    # absent, nil or blank value, else yields the value and records
    # :invalid when the block returns nil. Every String reaching missing?
    # or the block is readable. Returns the parsed value, or nil when the
    # field failed.
    def check(field, raw, errors)
      return if errors.key?(field)

      value = raw[field]
      if value.is_a?(::String) && !readable_string?(value)
        errors[field] << :invalid
        return
      end

      if missing?(value)
        errors[field] << :missing
        return
      end

      parsed = yield value
      errors[field] << :invalid if parsed.nil?
      parsed
    end

    # UTF-8 or US-ASCII with valid bytes. Checked without applying any
    # pattern, so a foreign encoding cannot raise.
    def readable_string?(value)
      READABLE_ENCODINGS.include?(value.encoding) && value.valid_encoding?
    end

    # Called only with a nil, a non-String or a readable String.
    def missing?(value)
      return true if value.nil?
      return false unless value.is_a?(::String)

      value.gsub(BLANK_CHARACTER, "").empty?
    end

    # Removes leading and trailing blank characters. Called only with a
    # readable String (check gates the encoding).
    def trim(text)
      text.gsub(SURROUNDING_BLANK, "")
    end

    # A DateTime is refused: one built from a wall-clock reading carries an
    # implicit offset, which is a zone guess. getutc returns a copy, so the
    # caller's Time is not changed.
    def parse_received_at(value)
      time =
        if value.is_a?(::String)
          parse_zoned_iso_time(value)
        elsif value.is_a?(::Time) || value.is_a?(::ActiveSupport::TimeWithZone)
          value.getutc
        end
      return if time.nil?
      return if time < RECEIVED_AT_FLOOR || time > Time.current + FUTURE_TOLERANCE

      time
    end

    def parse_zoned_iso_time(value)
      text = trim(value)
      match = ZONED_ISO_TIME.match(text)
      return if match.nil? || !valid_civil?(match)

      Time.iso8601(text).utc
    rescue ArgumentError
      nil
    end

    def parse_date_of_birth(value, received_date)
      date = parse_date(value)
      return if date.nil? || date < DATE_FLOOR
      return if received_date && date > received_date

      date
    end

    # Compared to date_of_birth only when that parsed; an invalid date of
    # birth is reported on its own field.
    def parse_service_date(value, received_date, date_of_birth)
      date = parse_date(value)
      return if date.nil? || date < DATE_FLOOR
      return if received_date && date > received_date + SERVICE_DATE_LEAD_DAYS
      return if date_of_birth && date < date_of_birth

      date
    end

    # A Date, or a String in ISO_DATE form naming a real calendar day. A
    # DateTime is a Date subclass that carries a time, so it is refused. A
    # Date is rebuilt as a plain Gregorian Date from its day number (jd),
    # so a Julian-calendar Date or a subclass is bounded, serialised and
    # stored as the Gregorian day it names; its own gregorian, iso8601 and
    # to_s are never called.
    def parse_date(value)
      if value.is_a?(::String)
        match = ISO_DATE.match(trim(value))
        return if match.nil? || !valid_civil?(match)

        Date.new(match[:year].to_i, match[:month].to_i, match[:day].to_i)
      elsif value.is_a?(::Date) && !value.is_a?(::DateTime)
        ::Date.jd(value.jd, ::Date::GREGORIAN)
      end
    end

    def valid_civil?(match)
      Date.valid_civil?(match[:year].to_i, match[:month].to_i, match[:day].to_i)
    end

    def parse_callback_number(value)
      return unless value.is_a?(::String)

      text = trim(value)
      return unless CALLBACK_NUMBER.match?(text)

      digits = text.delete("^0-9")
      digits = digits.delete_prefix("1") if digits.length == 11
      digits.length == 10 ? digits : nil
    end
  end
end
