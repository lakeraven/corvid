# frozen_string_literal: true

module Corvid
  # Records an after-hours intake (corvid#329): the structured voicemail a
  # caller leaves outside clinic hours. `tenant:` is required and a blank
  # value raises MissingTenantContextError; TenantContext is never read to
  # fill one in (ADR 0002). `facility:` is optional and a blank value is
  # stored as nil. The vault is injected (`vault:`, default
  # `Corvid.vault_text_gateway`).
  #
  # `#record(fields)` takes exactly these keys, as symbols or strings:
  # patient_name, date_of_birth, vendor, service_date, callback_number,
  # nature_of_emergency and received_at. Every field is checked before
  # anything is written. A field that is absent, nil, empty or whitespace
  # only is `:missing`; a value of the wrong type or form is `:invalid`; a key
  # outside the set is `:unrecognized`. Any error returns a rejected Result
  # naming every failing field, with no vault call and no row. Nothing is
  # defaulted, guessed or coerced from another type.
  #
  # - patient_name, vendor, nature_of_emergency: Strings, stored stripped.
  # - date_of_birth: an ISO 8601 calendar date (YYYY-MM-DD) or a Date, not
  #   before 1900-01-01 and not after the UTC date of received_at.
  # - service_date: same forms, not before date_of_birth (or 1900-01-01) and
  #   at most one day after the UTC date of received_at.
  # - received_at: an ISO 8601 timestamp with a zone (Z or +hh:mm) or a
  #   Time, not before 2000-01-01 UTC and not more than five minutes ahead
  #   of the clock; stored in UTC. A bare date or zone-less time is refused
  #   because reading it in the server's zone would be a guess.
  # - callback_number: a String that is a ten-digit North American number,
  #   optionally with a leading 1 or +1 and single space, dot or hyphen
  #   separators; the vault receives the ten digits.
  #
  # Once the fields are valid, a conflicting ambient tenant raises
  # CrossTenantAccessError. The five PHI values then go to the vault under
  # the new intake identifier and only the returned tokens are written
  # (ADR 0003). A vault StoreError propagates and no row is created. No raw
  # value is placed in an exception message or a log.
  #
  # `#find(id)` returns this tenant's intake (and this facility's, when the
  # service has one) or nil. It filters by tenant explicitly rather than
  # relying on the TenantScoped default scope.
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

    # A North American number: optional 1 or +1, area code (optionally in
    # parentheses), exchange and line, with at most one space, dot or hyphen
    # between groups. Anything else (an extension, a letter, another country
    # code, a slash) is refused rather than trimmed to ten digits.
    CALLBACK_NUMBER = /\A(?:\+?1[ .-]?)?(?:\(\d{3}\)|\d{3})[ .-]?\d{3}[ .-]?\d{4}\z/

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
      assign_explicit_scope!(tenant: tenant, facility: facility)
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
      return if id.nil?

      guard_ambient_tenant!
      scope.find_by(id: id)
    end

    private

    attr_reader :vault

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
    # valid field: stripped text, ISO date strings for the vault, digits for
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
        text = check(field, raw, errors) { |v| v.strip if v.is_a?(::String) && v.valid_encoding? }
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

    # Symbol and string keys are both accepted. A key outside FIELDS is
    # named as unrecognized; a field given under both a symbol and a string
    # key is ambiguous and refused as invalid.
    def normalise_keys(fields, errors)
      raw = {}
      fields.each do |key, value|
        name = key.is_a?(::String) || key.is_a?(::Symbol) ? key.to_sym : nil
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

    # Records :missing for an absent, nil or blank value, else yields the
    # value and records :invalid when the block returns nil. Returns the
    # parsed value, or nil when the field failed.
    def check(field, raw, errors)
      return if errors.key?(field)

      value = raw[field]
      if missing?(value)
        errors[field] << :missing
        return
      end

      parsed = yield value
      errors[field] << :invalid if parsed.nil?
      parsed
    end

    def missing?(value)
      return true if value.nil?
      return false unless value.is_a?(::String)

      value.valid_encoding? && value.strip.empty?
    end

    def parse_received_at(value)
      time =
        if value.is_a?(::String)
          parse_zoned_iso_time(value.strip)
        elsif value.is_a?(::Time)
          value.utc
        elsif value.is_a?(::DateTime)
          value.to_time.utc
        end
      return if time.nil?
      return if time < RECEIVED_AT_FLOOR || time > Time.current + FUTURE_TOLERANCE

      time
    end

    def parse_zoned_iso_time(text)
      return unless text.valid_encoding?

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
    # DateTime is a Date subclass that carries a time, so it is refused.
    def parse_date(value)
      if value.is_a?(::String)
        return unless value.valid_encoding?

        match = ISO_DATE.match(value.strip)
        return if match.nil? || !valid_civil?(match)

        Date.new(match[:year].to_i, match[:month].to_i, match[:day].to_i)
      elsif value.is_a?(::Date) && !value.is_a?(::DateTime)
        value
      end
    end

    def valid_civil?(match)
      Date.valid_civil?(match[:year].to_i, match[:month].to_i, match[:day].to_i)
    end

    def parse_callback_number(value)
      return unless value.is_a?(::String) && value.valid_encoding?

      text = value.strip
      return unless CALLBACK_NUMBER.match?(text)

      digits = text.delete("^0-9")
      digits = digits.delete_prefix("1") if digits.length == 11
      digits.length == 10 ? digits : nil
    end
  end
end
