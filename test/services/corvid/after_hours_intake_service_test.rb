# frozen_string_literal: true

require "test_helper"

# corvid#329 (slice 1): after-hours intake. A caller's structured voicemail is
# recorded with every required field validated on intake. A missing field
# rejects the intake with that field named; nothing is defaulted. PHI goes only
# to the vault (ADR 0003); the service takes an explicit tenant (ADR 0002).
class Corvid::AfterHoursIntakeServiceTest < ActiveSupport::TestCase
  TENANT = "tnt_329"
  OTHER_TENANT = "tnt_329_other"
  AMBIENT_TENANT = "tnt_329_ambient"
  FACILITY = "fac_329"
  OTHER_FACILITY = "fac_329_other"

  # 2026-03-02 21:15 at -07:00 is 2026-03-03 04:15 UTC, so the UTC date of
  # received_at (2026-03-03) differs from its local date.
  RECEIVED_AT_STRING = "2026-03-02T21:15:00-07:00"
  RECEIVED_AT_UTC = Time.utc(2026, 3, 3, 4, 15, 0)
  NOW = Time.utc(2026, 3, 3, 5, 0, 0)

  PATIENT_NAME = "Synthetic Caller A"
  VENDOR = "Synthetic Vendor Clinic 329"
  NATURE = "Synthetic emergency narrative 329"
  DOB = "1980-04-12"
  SERVICE_DATE = "2026-03-02"
  CALLBACK = "(555) 555-0142"
  CALLBACK_DIGITS = "5555550142"

  FIELDS = %i[patient_name date_of_birth vendor service_date callback_number nature_of_emergency received_at].freeze

  KIND_BY_FIELD = {
    patient_name: :intake_patient_name,
    date_of_birth: :intake_date_of_birth,
    vendor: :intake_vendor,
    callback_number: :intake_callback_number,
    nature_of_emergency: :intake_nature_of_emergency
  }.freeze

  TOKEN_COLUMN_BY_KIND = {
    intake_patient_name: :patient_name_token,
    intake_date_of_birth: :date_of_birth_token,
    intake_vendor: :vendor_token,
    intake_callback_number: :callback_number_token,
    intake_nature_of_emergency: :emergency_nature_token
  }.freeze

  # Records every store call and returns a distinct token. Raises StoreError on
  # the nth call when fail_on is set.
  class RecordingVault
    attr_reader :calls

    def initialize(fail_on: nil)
      @calls = []
      @fail_on = fail_on
    end

    def store(case_token:, kind:, text:)
      @calls << { case_token: case_token, kind: kind, text: text }
      if @fail_on && @calls.size == @fail_on
        raise Corvid::VaultTextGateway::StoreError, "Vault text store failed for kind #{kind}: synthetic"
      end

      "tok_329_#{kind}_#{@calls.size}"
    end

    def fetch(_token)
      raise "fetch must not be called by record"
    end
  end

  setup do
    Corvid::TenantContext.reset!
    travel_to NOW
  end

  teardown do
    travel_back
    Corvid::TenantContext.reset!
  end

  def valid_fields(overrides = {})
    {
      patient_name: PATIENT_NAME,
      date_of_birth: DOB,
      vendor: VENDOR,
      service_date: SERVICE_DATE,
      callback_number: CALLBACK,
      nature_of_emergency: NATURE,
      received_at: RECEIVED_AT_STRING
    }.merge(overrides)
  end

  def service(tenant: TENANT, facility: nil, vault: RecordingVault.new)
    Corvid::AfterHoursIntakeService.new(tenant: tenant, facility: facility, vault: vault)
  end

  def intake_count
    Corvid::AfterHoursIntake.unscoped.count
  end

  def assert_rejected_with(result, expected_errors, vault)
    refute result.accepted?, "expected rejection, got accepted"
    assert result.rejected?
    assert_nil result.intake
    assert_equal expected_errors, result.errors
    assert_equal 0, intake_count, "a rejected intake must create no row"
    assert_equal [], vault.calls, "a rejected intake must make no vault store call"
  end

  def assert_field_rejected(field, value, reason)
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(field => value))
    assert_rejected_with(result, { field => [ reason ] }, vault)
  end

  def assert_field_accepted(field, value)
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(field => value))
    assert result.accepted?, "#{field}=#{value.inspect} should be accepted, got #{result.errors.inspect}"
    result
  end

  # -- construction ---------------------------------------------------------

  test "nil tenant raises MissingTenantContextError even when TenantContext is set" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) { Corvid::AfterHoursIntakeService.new(tenant: nil) }
  end

  test "blank tenant raises MissingTenantContextError even when TenantContext is set" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    [ "", "   " ].each do |blank|
      assert_raises(Corvid::MissingTenantContextError) { Corvid::AfterHoursIntakeService.new(tenant: blank) }
    end
  end

  # Review fix 1: tenant and facility are scalar Strings. A collection would
  # become an SQL IN predicate and read across tenants or facilities.
  NON_STRING_SCOPES = {
    "an Array of strings" => [ TENANT, OTHER_TENANT ],
    "a Hash" => { tenant: TENANT },
    "a Symbol" => :tnt_329,
    "an Integer" => 329
  }.freeze

  def assert_argument_error_without_value(label, &block)
    error = assert_raises(ArgumentError, label, &block)
    refute_includes error.message, OTHER_TENANT, "#{label}: the message must not echo the given value"
    refute_includes error.message, OTHER_FACILITY, "#{label}: the message must not echo the given value"
    error
  end

  test "a tenant that is not a String raises ArgumentError at construction" do
    NON_STRING_SCOPES.each do |label, tenant|
      assert_argument_error_without_value("tenant as #{label}") do
        Corvid::AfterHoursIntakeService.new(tenant: tenant, vault: RecordingVault.new)
      end
    end
  end

  test "a facility that is not nil or a String raises ArgumentError at construction" do
    # A blank String facility is still stored as nil.
    [ "", "   " ].each { |blank| assert_nil service(facility: blank).facility }
    {
      "an Array of strings" => [ FACILITY, OTHER_FACILITY ],
      "a Hash" => { facility: FACILITY },
      "a Symbol" => :fac_329,
      "an Integer" => 329
    }.each do |label, facility|
      assert_argument_error_without_value("facility as #{label}") do
        Corvid::AfterHoursIntakeService.new(tenant: TENANT, facility: facility, vault: RecordingVault.new)
      end
    end
  end

  test "a tenant or facility String that is not valid UTF-8 or US-ASCII raises ArgumentError at construction" do
    unreadable = {
      "invalid UTF-8" => "tnt_329\xFF".dup.force_encoding("UTF-8"),
      "UTF-16LE" => TENANT.encode("UTF-16LE")
    }
    unreadable.each do |label, value|
      assert_raises(ArgumentError, "tenant as #{label}") do
        Corvid::AfterHoursIntakeService.new(tenant: value, vault: RecordingVault.new)
      end
      assert_raises(ArgumentError, "facility as #{label}") do
        Corvid::AfterHoursIntakeService.new(tenant: TENANT, facility: value, vault: RecordingVault.new)
      end
    end
  end

  test "regression: an Array tenant naming another tenant cannot build a service that reads its intake" do
    service(tenant: OTHER_TENANT).record(valid_fields)
    assert_equal 1, intake_count
    assert_argument_error_without_value("tenant: [TENANT, OTHER_TENANT]") do
      Corvid::AfterHoursIntakeService.new(tenant: [ TENANT, OTHER_TENANT ], vault: RecordingVault.new)
    end
  end

  test "regression: an Array facility naming another facility cannot build a service that reads its intake" do
    service(facility: OTHER_FACILITY).record(valid_fields)
    assert_equal 1, intake_count
    assert_argument_error_without_value("facility: [FACILITY, OTHER_FACILITY]") do
      Corvid::AfterHoursIntakeService.new(
        tenant: TENANT, facility: [ FACILITY, OTHER_FACILITY ], vault: RecordingVault.new
      )
    end
  end

  test "default vault is Corvid.vault_text_gateway and round-trips through the MockAdapter" do
    result = Corvid::AfterHoursIntakeService.new(tenant: TENANT).record(valid_fields)
    assert result.accepted?, result.errors.inspect
    intake = result.intake
    gateway = Corvid.vault_text_gateway

    assert_equal PATIENT_NAME, gateway.fetch(intake.patient_name_token)
    assert_equal DOB, gateway.fetch(intake.date_of_birth_token)
    assert_equal VENDOR, gateway.fetch(intake.vendor_token)
    assert_equal CALLBACK_DIGITS, gateway.fetch(intake.callback_number_token)
    assert_equal NATURE, gateway.fetch(intake.emergency_nature_token)
  end

  # -- accepted -------------------------------------------------------------

  test "a complete intake is accepted and persisted with vault tokens only" do
    vault = RecordingVault.new
    result = service(facility: FACILITY, vault: vault).record(valid_fields)

    assert result.accepted?, result.errors.inspect
    refute result.rejected?
    assert_equal({}, result.errors)
    assert_equal 1, intake_count

    intake = result.intake
    assert_kind_of Corvid::AfterHoursIntake, intake
    assert intake.persisted?
    row = Corvid::AfterHoursIntake.unscoped.find(intake.id)
    assert_equal TENANT, row.tenant_identifier
    assert_equal FACILITY, row.facility_identifier
    assert row.intake_identifier.present?
    assert_equal RECEIVED_AT_UTC, row.received_at
    assert_equal 0, row.received_at.utc_offset
    assert_equal Date.new(2026, 3, 2), row.service_date
    assert_kind_of Date, row.service_date
  end

  test "facility is nil when the service has none" do
    result = service.record(valid_fields)
    assert result.accepted?, result.errors.inspect
    assert_nil Corvid::AfterHoursIntake.unscoped.find(result.intake.id).facility_identifier
  end

  test "the vault is called once per PHI field with the intake identifier and the pinned kinds" do
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields)
    assert result.accepted?, result.errors.inspect
    row = Corvid::AfterHoursIntake.unscoped.find(result.intake.id)

    assert_equal 5, vault.calls.size
    assert_equal KIND_BY_FIELD.values.sort, vault.calls.map { |c| c[:kind] }.sort
    vault.calls.each { |c| assert_equal row.intake_identifier, c[:case_token] }

    texts = vault.calls.to_h { |c| [ c[:kind], c[:text] ] }
    assert_equal PATIENT_NAME, texts[:intake_patient_name]
    assert_equal DOB, texts[:intake_date_of_birth]
    assert_equal VENDOR, texts[:intake_vendor]
    assert_equal CALLBACK_DIGITS, texts[:intake_callback_number]
    assert_equal NATURE, texts[:intake_nature_of_emergency]
  end

  test "each token column holds exactly what the vault returned for its kind" do
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields)
    assert result.accepted?, result.errors.inspect
    row = Corvid::AfterHoursIntake.unscoped.find(result.intake.id)

    vault.calls.each_with_index do |call, i|
      column = TOKEN_COLUMN_BY_KIND.fetch(call[:kind])
      assert_equal "tok_329_#{call[:kind]}_#{i + 1}", row.public_send(column)
    end
  end

  test "text values are stored stripped of surrounding whitespace" do
    vault = RecordingVault.new
    result = service(vault: vault).record(
      valid_fields(patient_name: "  #{PATIENT_NAME}  ", vendor: "\t#{VENDOR} ", nature_of_emergency: " #{NATURE}\n")
    )
    assert result.accepted?, result.errors.inspect
    texts = vault.calls.to_h { |c| [ c[:kind], c[:text] ] }
    assert_equal PATIENT_NAME, texts[:intake_patient_name]
    assert_equal VENDOR, texts[:intake_vendor]
    assert_equal NATURE, texts[:intake_nature_of_emergency]
  end

  # Amendment 2, rule 2.
  test "text values are stored stripped of surrounding Unicode whitespace and format characters" do
    vault = RecordingVault.new
    result = service(vault: vault).record(
      valid_fields(
        patient_name: "\u00A0#{PATIENT_NAME}\u3000",
        vendor: "\uFEFF\u2003#{VENDOR}\u200B",
        nature_of_emergency: "\u0085 #{NATURE}\u00A0\u200B"
      )
    )
    assert result.accepted?, result.errors.inspect
    texts = vault.calls.to_h { |c| [ c[:kind], c[:text] ] }
    assert_equal PATIENT_NAME, texts[:intake_patient_name]
    assert_equal VENDOR, texts[:intake_vendor]
    assert_equal NATURE, texts[:intake_nature_of_emergency]
  end

  test "a persisted row holds none of the raw input strings" do
    result = service(facility: FACILITY).record(valid_fields)
    assert result.accepted?, result.errors.inspect
    row = Corvid::AfterHoursIntake.unscoped.find(result.intake.id)
    serialized = row.attributes.values.map(&:to_s)

    [ PATIENT_NAME, VENDOR, NATURE, DOB, CALLBACK, CALLBACK_DIGITS, "555-0142" ].each do |raw|
      serialized.each do |value|
        refute value.include?(raw), "row value #{value.inspect} contains raw input #{raw.inspect}"
      end
    end
  end

  test "string keys are accepted" do
    result = service.record(valid_fields.transform_keys(&:to_s))
    assert result.accepted?, result.errors.inspect
    assert_equal 1, intake_count
  end

  test "two accepted intakes get distinct intake identifiers" do
    a = service.record(valid_fields).intake
    b = service.record(valid_fields(patient_name: "Synthetic Caller B")).intake
    refute_equal a.intake_identifier, b.intake_identifier
  end

  # -- missing: one test per required field ---------------------------------

  FIELDS.each do |field|
    test "omitting, nil, empty or whitespace #{field} rejects with #{field} missing and nothing else" do
      absent = valid_fields.except(field)
      variants = { "absent" => absent }
      [ nil, "", "   " ].each { |v| variants[v.inspect] = valid_fields(field => v) }

      variants.each do |label, fields|
        vault = RecordingVault.new
        result = service(vault: vault).record(fields)
        refute result.accepted?, "#{field} #{label} should be rejected"
        assert_rejected_with(result, { field => [ :missing ] }, vault)
      end
    end
  end

  # Amendment 2, rule 1: a value that is empty once Unicode whitespace
  # ([[:space:]]) and invisible format characters (\p{Cf}) are removed is
  # missing, for every field.
  UNICODE_BLANKS = [
    "\u00A0", "\u3000", "\u2003", "\u0085", "\u200B", "\uFEFF", " \u00A0\u200B ", "\u3000\uFEFF\u2003\t"
  ].freeze

  FIELDS.each do |field|
    test "#{field} made only of Unicode whitespace or format characters is missing" do
      UNICODE_BLANKS.each do |blank|
        vault = RecordingVault.new
        result = service(vault: vault).record(valid_fields(field => blank))
        refute result.accepted?, "#{field}=#{blank.inspect} should be rejected as missing"
        assert_equal({ field => [ :missing ] }, result.errors, "#{field}=#{blank.inspect}")
        assert_rejected_with(result, { field => [ :missing ] }, vault)
      end
    end
  end

  test "errors name every missing field at once" do
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields.except(:vendor).merge(callback_number: "  "))
    assert_rejected_with(result, { vendor: [ :missing ], callback_number: [ :missing ] }, vault)
  end

  test "an empty hash names all seven fields missing" do
    vault = RecordingVault.new
    result = service(vault: vault).record({})
    assert_rejected_with(result, FIELDS.to_h { |f| [ f, [ :missing ] ] }, vault)
  end

  # -- unrecognized keys ----------------------------------------------------

  test "an unrecognized key rejects the intake and is named" do
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(tribal_affiliation: "x"))
    assert_rejected_with(result, { tribal_affiliation: [ :unrecognized ] }, vault)
  end

  test "an unrecognized string key is named as a symbol" do
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields.transform_keys(&:to_s).merge("notes" => "free text"))
    assert_rejected_with(result, { notes: [ :unrecognized ] }, vault)
  end

  # Review fix 2: a String key that is not readable UTF-8 or US-ASCII is never
  # converted to a Symbol; it is named as unrecognized and other fields are
  # still checked.
  def record_without_raising(fields, vault)
    service(vault: vault).record(fields)
  rescue StandardError => e
    flunk "expected a rejected Result, got #{e.class}"
  end

  # Compares errors without a diff: a key in a foreign encoding cannot be
  # rendered into a UTF-8 failure message.
  def assert_errors_safely(expected, result, label = nil)
    shown = result.errors.map { |k, v| "#{k.to_s.dump}(#{k.to_s.encoding})=>#{v.inspect}" }.join(", ")
    assert expected == result.errors, "#{label}: expected #{expected.inspect}, got {#{shown}}"
  end

  test "an invalidly encoded string key is unrecognized and other fields are still checked" do
    bad_key = "\xFF".dup.force_encoding("UTF-8")
    refute bad_key.valid_encoding?
    vault = RecordingVault.new
    result = record_without_raising(valid_fields(vendor: nil).merge(bad_key => "x"), vault)
    assert_rejected_with(result, { unrecognized_key: [ :unrecognized ], vendor: [ :missing ] }, vault)
  end

  test "a string key in an encoding other than UTF-8 or US-ASCII is unrecognized" do
    {
      "UTF-16LE" => "notes".encode("UTF-16LE"),
      "binary with a high byte" => "notes\xFF".b,
      "binary ASCII-only" => "notes".b
    }.each do |label, bad_key|
      vault = RecordingVault.new
      result = record_without_raising(valid_fields(vendor: nil).merge(bad_key => "x"), vault)
      assert_errors_safely({ unrecognized_key: [ :unrecognized ], vendor: [ :missing ] }, result, label)
      assert_rejected_with(result, { unrecognized_key: [ :unrecognized ], vendor: [ :missing ] }, vault)
    end
  end

  test "a UTF-16LE key spelling vendor is unrecognized, not accepted as vendor" do
    vault = RecordingVault.new
    result = record_without_raising(valid_fields.except(:vendor).merge("vendor".encode("UTF-16LE") => VENDOR), vault)
    assert_errors_safely({ unrecognized_key: [ :unrecognized ], vendor: [ :missing ] }, result, "UTF-16LE vendor")
    assert_rejected_with(result, { unrecognized_key: [ :unrecognized ], vendor: [ :missing ] }, vault)
  end

  # -- string fields --------------------------------------------------------

  %i[patient_name vendor nature_of_emergency].each do |field|
    test "#{field} that is not a String is invalid" do
      assert_field_rejected(field, 42, :invalid)
      assert_field_rejected(field, [ "Synthetic" ], :invalid)
    end
  end

  # -- date_of_birth --------------------------------------------------------

  test "date_of_birth must be a real ISO calendar date" do
    [ "2001-02-30", "02/03/2001", "2001-2-3", "1980-13-01", "not a date", "19800412" ].each do |bad|
      assert_field_rejected(:date_of_birth, bad, :invalid)
    end
  end

  test "date_of_birth of another type is invalid" do
    assert_field_rejected(:date_of_birth, 19_800_412, :invalid)
    assert_field_rejected(:date_of_birth, Time.utc(1980, 4, 12), :invalid)
  end

  test "date_of_birth before 1900-01-01 is invalid and 1900-01-01 is accepted" do
    assert_field_rejected(:date_of_birth, "1899-12-31", :invalid)
    assert_field_accepted(:date_of_birth, "1900-01-01")
  end

  test "date_of_birth after the UTC date of received_at is invalid" do
    # received_at's UTC date is 2026-03-03 (its local date is 2026-03-02).
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(date_of_birth: "2026-03-04", service_date: "2026-03-04"))
    assert_rejected_with(result, { date_of_birth: [ :invalid ] }, vault)
  end

  test "date_of_birth on the UTC date of received_at is accepted" do
    result = service.record(valid_fields(date_of_birth: "2026-03-03", service_date: "2026-03-03"))
    assert result.accepted?, result.errors.inspect
  end

  test "date_of_birth as a Date object is accepted under the same rules" do
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(date_of_birth: Date.new(1980, 4, 12)))
    assert result.accepted?, result.errors.inspect
    assert_equal DOB, vault.calls.find { |c| c[:kind] == :intake_date_of_birth }[:text]

    Corvid::AfterHoursIntake.unscoped.delete_all
    assert_field_rejected(:date_of_birth, Date.new(1899, 12, 31), :invalid)
  end

  # Review fix 3: a Date is read as its Gregorian equivalent before any
  # comparison or serialisation. Julian 1900-02-29 is Gregorian 1900-03-13.
  def vault_text(vault, kind)
    vault.calls.find { |c| c[:kind] == kind }&.fetch(:text)
  end

  test "a Julian-calendar date_of_birth is accepted and the vault receives its Gregorian date" do
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(date_of_birth: Date.new(1900, 2, 29, Date::JULIAN)))
    assert result.accepted?, result.errors.inspect
    assert_equal "1900-03-13", vault_text(vault, :intake_date_of_birth)

    # A proleptic Gregorian Date is accepted unchanged.
    Corvid::AfterHoursIntake.unscoped.delete_all
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(date_of_birth: Date.new(1980, 4, 12, Date::GREGORIAN)))
    assert result.accepted?, result.errors.inspect
    assert_equal DOB, vault_text(vault, :intake_date_of_birth)
  end

  test "a Julian-calendar date_of_birth is bounded by its Gregorian date" do
    # Julian 1899-12-25 is Gregorian 1900-01-06; Julian 1899-12-15 is Gregorian 1899-12-27.
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(date_of_birth: Date.new(1899, 12, 25, Date::JULIAN)))
    assert result.accepted?, result.errors.inspect
    assert_equal "1900-01-06", vault_text(vault, :intake_date_of_birth)

    Corvid::AfterHoursIntake.unscoped.delete_all
    assert_field_rejected(:date_of_birth, Date.new(1899, 12, 15, Date::JULIAN), :invalid)
  end

  # -- service_date ---------------------------------------------------------

  test "service_date must be a real ISO calendar date" do
    [ "2026-02-30", "03/02/2026", "2026-3-2", "yesterday" ].each do |bad|
      assert_field_rejected(:service_date, bad, :invalid)
    end
  end

  test "service_date of another type is invalid" do
    assert_field_rejected(:service_date, 20_260_302, :invalid)
  end

  test "service_date may be one day after the UTC date of received_at but not two" do
    assert_field_accepted(:service_date, "2026-03-04")
    Corvid::AfterHoursIntake.unscoped.delete_all
    assert_field_rejected(:service_date, "2026-03-05", :invalid)
  end

  test "service_date earlier than date_of_birth is invalid" do
    assert_field_rejected(:service_date, "1980-04-11", :invalid)
    assert_field_accepted(:service_date, "1980-04-12")
  end

  test "service_date is not compared to an invalid date_of_birth" do
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(date_of_birth: "2030-01-01"))
    assert_rejected_with(result, { date_of_birth: [ :invalid ] }, vault)
  end

  test "service_date as a Date object is accepted and stored as a Date" do
    result = assert_field_accepted(:service_date, Date.new(2026, 3, 2))
    assert_equal Date.new(2026, 3, 2), Corvid::AfterHoursIntake.unscoped.find(result.intake.id).service_date
    Corvid::AfterHoursIntake.unscoped.delete_all
    assert_field_rejected(:service_date, Date.new(2026, 3, 5), :invalid)
  end

  test "a Julian-calendar service_date is stored as its Gregorian date and bounded by it" do
    # Julian 2026-02-17 is Gregorian 2026-03-02; Julian 2026-03-02 is Gregorian 2026-03-15.
    result = assert_field_accepted(:service_date, Date.new(2026, 2, 17, Date::JULIAN))
    stored = Corvid::AfterHoursIntake.unscoped.find(result.intake.id).service_date
    assert_equal Date.new(2026, 3, 2), stored
    assert_equal "2026-03-02", stored.iso8601

    Corvid::AfterHoursIntake.unscoped.delete_all
    assert_field_rejected(:service_date, Date.new(2026, 3, 2, Date::JULIAN), :invalid)
  end

  # -- received_at ----------------------------------------------------------

  test "received_at with Z is accepted and stored in UTC" do
    result = assert_field_accepted(:received_at, "2026-03-03T04:15:00Z")
    assert_equal RECEIVED_AT_UTC, Corvid::AfterHoursIntake.unscoped.find(result.intake.id).received_at
  end

  test "received_at without a zone, or as a bare date, is invalid" do
    vault = RecordingVault.new
    %w[2026-03-02T21:15:00 2026-03-02].each do |bad|
      result = service(vault: vault).record(valid_fields(received_at: bad))
      refute result.accepted?
      assert_equal [ :invalid ], result.errors[:received_at], "received_at=#{bad.inspect}"
    end
    assert_equal 0, intake_count
    assert_equal [], vault.calls
  end

  test "received_at that is not a timestamp string is invalid" do
    vault = RecordingVault.new
    [ "last night", 1_772_511_300, Date.new(2026, 3, 2) ].each do |bad|
      result = service(vault: vault).record(valid_fields(received_at: bad))
      refute result.accepted?
      assert_equal [ :invalid ], result.errors[:received_at], "received_at=#{bad.inspect}"
    end
    assert_equal 0, intake_count
    assert_equal [], vault.calls
  end

  test "received_at as a Time or TimeWithZone is accepted" do
    result = assert_field_accepted(:received_at, RECEIVED_AT_UTC)
    assert_equal RECEIVED_AT_UTC, result.intake.reload.received_at
    zoned = RECEIVED_AT_UTC.in_time_zone("America/Denver")
    result = assert_field_accepted(:received_at, zoned)
    assert_equal RECEIVED_AT_UTC, Corvid::AfterHoursIntake.unscoped.find(result.intake.id).received_at
  end

  # Amendment 2, rule 3: a DateTime built from a wall-clock reading carries an
  # implicit offset, which is a zone guess.
  test "received_at as a DateTime is invalid" do
    [ DateTime.new(2026, 3, 3, 4, 15, 0), DateTime.new(2026, 3, 2, 21, 15, 0, "-07:00") ].each do |bad|
      vault = RecordingVault.new
      result = service(vault: vault).record(valid_fields(received_at: bad))
      assert_rejected_with(result, { received_at: [ :invalid ] }, vault)
    end
  end

  # Amendment 2, rule 4.
  test "record does not mutate the caller's received_at Time" do
    t = Time.new(2026, 3, 2, 21, 15, 0, "-07:00")
    result = service.record(valid_fields(received_at: t))
    assert result.accepted?, result.errors.inspect
    assert_equal(-7 * 3600, t.utc_offset)
    assert_equal RECEIVED_AT_UTC, Corvid::AfterHoursIntake.unscoped.find(result.intake.id).received_at
  end

  test "received_at more than five minutes in the future is invalid" do
    assert_field_accepted(:received_at, (NOW + 4.minutes).iso8601)
    Corvid::AfterHoursIntake.unscoped.delete_all
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(received_at: (NOW + 6.minutes).iso8601))
    refute result.accepted?
    assert_equal [ :invalid ], result.errors[:received_at]
    assert_equal 0, intake_count
    assert_equal [], vault.calls
  end

  test "received_at before 2000-01-01 UTC is invalid" do
    vault = RecordingVault.new
    result = service(vault: vault).record(
      valid_fields(received_at: "1999-12-31T23:59:59Z", date_of_birth: "1980-04-12", service_date: "1999-12-31")
    )
    refute result.accepted?
    assert_equal [ :invalid ], result.errors[:received_at]
    assert_equal 0, intake_count
    assert_equal [], vault.calls
  end

  # -- callback_number ------------------------------------------------------

  test "callback_number formats that normalise to ten digits are accepted and the vault gets the digits" do
    [ "555-555-0142", "(555) 555-0142", "555.555.0142", "+1 555 555 0142", "1-555-555-0142",
      "+1 (555) 555-0142", "5555550142", " 555 555 0142 " ].each do |good|
      vault = RecordingVault.new
      result = service(vault: vault).record(valid_fields(callback_number: good))
      assert result.accepted?, "#{good.inspect} should be accepted, got #{result.errors.inspect}"
      assert_equal CALLBACK_DIGITS, vault.calls.find { |c| c[:kind] == :intake_callback_number }[:text]
    end
  end

  test "callback_number that is not ten digits after normalising is invalid" do
    [ "555-0142", "555-555-O142", "555-555-0142 ext 9", "55555501420", "+44 555 555 0142",
      "11-555-555-0142", "555/555/0142", "+1 +1 555 555 0142" ].each do |bad|
      assert_field_rejected(:callback_number, bad, :invalid)
    end
  end

  # Amendment 2, rule 5: NANP area code and exchange each start with 2-9.
  test "callback_number whose area code or exchange starts with 0 or 1 is invalid" do
    [ "000-000-0000", "(111) 555-0142", "555-155-0142", "1234567890", "+1 055 555 0142" ].each do |bad|
      assert_field_rejected(:callback_number, bad, :invalid)
    end
  end

  test "callback_number with area code and exchange starting 2-9 is accepted" do
    [ "555-555-0142", "200-200-0142", "(999) 999-0142", "+1 255 255 0142" ].each do |good|
      assert_field_accepted(:callback_number, good)
      Corvid::AfterHoursIntake.unscoped.delete_all
    end
  end

  test "callback_number that is not a String is invalid" do
    assert_field_rejected(:callback_number, 5_555_550_142, :invalid)
  end

  # -- vault failure --------------------------------------------------------

  test "a vault store failure propagates and leaves no intake row" do
    vault = RecordingVault.new(fail_on: 3)
    assert_raises(Corvid::VaultTextGateway::StoreError) { service(vault: vault).record(valid_fields) }
    assert_equal 0, intake_count
  end

  test "a vault failure on the last store also leaves no intake row" do
    vault = RecordingVault.new(fail_on: 5)
    assert_raises(Corvid::VaultTextGateway::StoreError) { service(vault: vault).record(valid_fields) }
    assert_equal 0, intake_count
  end

  # -- tenant ---------------------------------------------------------------

  test "the row's tenant is the service tenant with no ambient TenantContext" do
    assert_nil Corvid::TenantContext.current_tenant_identifier
    result = service.record(valid_fields)
    assert result.accepted?, result.errors.inspect
    assert_equal TENANT, Corvid::AfterHoursIntake.unscoped.find(result.intake.id).tenant_identifier
  end

  test "a matching ambient TenantContext is allowed" do
    with_tenant(TENANT) do
      result = service.record(valid_fields)
      assert result.accepted?, result.errors.inspect
    end
  end

  test "a different ambient TenantContext raises CrossTenantAccessError and creates nothing" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::CrossTenantAccessError) { service.record(valid_fields) }
    Corvid::TenantContext.reset!
    assert_equal 0, intake_count
  end

  # Amendment 2, rule 6.
  test "a different ambient TenantContext makes no vault store call" do
    vault = RecordingVault.new
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::CrossTenantAccessError) { service(vault: vault).record(valid_fields) }
    Corvid::TenantContext.reset!
    assert_equal [], vault.calls, "a cross-tenant refusal must make no vault store call"
    assert_equal 0, intake_count
  end

  # -- encoding (amendment 3, rule 1) ---------------------------------------

  # Each field's otherwise-valid String value.
  VALID_STRING_BY_FIELD = {
    patient_name: PATIENT_NAME,
    date_of_birth: DOB,
    vendor: VENDOR,
    service_date: SERVICE_DATE,
    callback_number: CALLBACK,
    nature_of_emergency: NATURE,
    received_at: RECEIVED_AT_STRING
  }.freeze

  # A String whose encoding is not UTF-8 or US-ASCII is invalid even when its
  # content is ASCII: it is not decoded, guessed or transcoded.
  def foreign_encoding_variants(field)
    valid = VALID_STRING_BY_FIELD.fetch(field)
    {
      "binary with a high byte" => "Jos\u00E9 Synthetic".b,
      "binary ASCII-only" => "Synthetic".b,
      "binary copy of the valid value" => valid.b,
      "ISO-8859-1" => "Cl\u00EDnica".encode("ISO-8859-1"),
      "UTF-16LE copy of the valid value" => valid.encode("UTF-16LE")
    }
  end

  def assert_field_rejected_without_raising(field, value, reason, label)
    vault = RecordingVault.new
    result = nil
    begin
      result = service(vault: vault).record(valid_fields(field => value))
    rescue StandardError => e
      flunk "#{field} #{label}: expected a rejected Result, got #{e.class}"
    end
    refute result.accepted?, "#{field} #{label} should be rejected"
    assert_equal({ field => [ reason ] }, result.errors, "#{field} #{label}")
    assert_rejected_with(result, { field => [ reason ] }, vault)
  end

  FIELDS.each do |field|
    test "#{field} as a String in an encoding other than UTF-8 or US-ASCII is invalid" do
      foreign_encoding_variants(field).each do |label, value|
        assert_field_rejected_without_raising(field, value, :invalid, label)
      end
    end

    test "#{field} as a UTF-8 String with invalid bytes is invalid" do
      bad = "Synthetic \xFF".dup.force_encoding("UTF-8")
      refute bad.valid_encoding?
      assert_field_rejected_without_raising(field, bad, :invalid, "invalid UTF-8")
    end

    test "#{field} as a US-ASCII String with a valid value is accepted" do
      value = VALID_STRING_BY_FIELD.fetch(field).encode("US-ASCII")
      assert_equal Encoding::US_ASCII, value.encoding
      assert_field_accepted(field, value)
    end
  end

  test "date_of_birth as US-ASCII 1980-04-12 is accepted and the vault gets the date" do
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(date_of_birth: "1980-04-12".encode("US-ASCII")))
    assert result.accepted?, result.errors.inspect
    assert_equal DOB, vault.calls.find { |c| c[:kind] == :intake_date_of_birth }[:text]
  end

  test "a binary patient_name and a missing vendor are both named" do
    vault = RecordingVault.new
    result = nil
    begin
      result = service(vault: vault).record(valid_fields(patient_name: "Jos\u00E9 Synthetic".b).except(:vendor))
    rescue StandardError => e
      flunk "expected a rejected Result, got #{e.class}"
    end
    assert_rejected_with(result, { patient_name: [ :invalid ], vendor: [ :missing ] }, vault)
  end

  test "a UTF-16LE received_at and an ISO-8859-1 nature_of_emergency are both named" do
    vault = RecordingVault.new
    result = nil
    begin
      result = service(vault: vault).record(
        valid_fields(
          received_at: RECEIVED_AT_STRING.encode("UTF-16LE"),
          nature_of_emergency: "Cl\u00EDnica".encode("ISO-8859-1")
        )
      )
    rescue StandardError => e
      flunk "expected a rejected Result, got #{e.class}"
    end
    assert_rejected_with(result, { received_at: [ :invalid ], nature_of_emergency: [ :invalid ] }, vault)
  end

  # -- invisible-only text is missing (amendment 3, rule 2) -----------------

  # Nothing is left once [[:space:]], \p{Cf}, \p{Cc} and the fillers U+034F,
  # U+115F, U+1160, U+2800, U+3164 and U+FFA0 are removed.
  INVISIBLE_ONLY = [
    "\u0000", "\u0001\u0002", "\u001F", "\u007F", "\u3164", "\u2800", "\u034F", "\u115F", "\u1160", "\uFFA0",
    " \u0000 \u3164\u2800 ", "\t\u034F\u00A0\u115F\u1160\uFFA0\u007F\u200B "
  ].freeze

  %i[patient_name vendor nature_of_emergency].each do |field|
    test "#{field} made only of control characters or invisible fillers is missing" do
      INVISIBLE_ONLY.each do |blank|
        assert_field_rejected_without_raising(field, blank, :missing, blank.inspect)
      end
    end
  end

  # -- find -----------------------------------------------------------------

  test "find returns this tenant's intake with no ambient TenantContext" do
    id = service.record(valid_fields).intake.id
    Corvid::TenantContext.reset!
    found = service.find(id)
    assert_kind_of Corvid::AfterHoursIntake, found
    assert_equal id, found.id
  end

  test "find returns nil for another tenant's intake" do
    other_id = service(tenant: OTHER_TENANT).record(valid_fields).intake.id
    assert_nil service.find(other_id)
  end

  test "find returns nil for an unknown id" do
    assert_nil service.find(-1)
    assert_nil service.find(nil)
  end

  test "find with a facility returns only that facility's intake" do
    id = service(facility: FACILITY).record(valid_fields).intake.id
    assert_equal id, service(facility: FACILITY).find(id)&.id
    assert_nil service(facility: OTHER_FACILITY).find(id)
  end

  test "find without a facility returns any facility's intake in the tenant" do
    id = service(facility: FACILITY).record(valid_fields).intake.id
    assert_equal id, service.find(id)&.id
  end

  # Review fix 1: find takes one Integer or String id and never picks one of
  # several rows.
  test "find with an Array or Hash id returns nil without raising, even for this tenant's own ids" do
    a = service.record(valid_fields).intake.id
    b = service.record(valid_fields(patient_name: "Synthetic Caller B")).intake.id
    # An Integer or a String id is accepted.
    assert_equal a, service.find(a)&.id
    assert_equal b, service.find(b.to_s)&.id
    [ [ a, b ], [ a ], [ a.to_s ], { id: a }, { "id" => a.to_s } ].each do |bad|
      found = :unset
      begin
        found = service.find(bad)
      rescue StandardError => e
        flunk "find(#{bad.class}) should return nil, got #{e.class}"
      end
      assert_nil found, "find(#{bad.inspect}) must return nil"
    end
  end

  # -- round 2: scope copies, blank and control scope, strict String ids,
  # -- Date subclasses -----------------------------------------------------

  # A String subclass is accepted as a tenant or facility, but the service
  # keeps a plain ::String copy.
  class SneakyString < String; end

  test "the service keeps its own copy of the tenant: mutating the caller's String later changes nothing" do
    other_id = service(tenant: OTHER_TENANT).record(valid_fields).intake.id
    t = +"tnt_329"
    s = service(tenant: t)
    t.replace(OTHER_TENANT)

    assert_nil s.find(other_id), "a tenant mutated after construction must not widen find to another tenant"
    result = s.record(valid_fields(patient_name: "Synthetic Caller B"))
    assert result.accepted?, result.errors.inspect
    assert_equal TENANT, Corvid::AfterHoursIntake.unscoped.find(result.intake.id).tenant_identifier
  end

  test "the service keeps its own copy of the facility: mutating the caller's String later changes nothing" do
    other_id = service(facility: OTHER_FACILITY).record(valid_fields).intake.id
    f = +"fac_329"
    s = service(facility: f)
    f.replace(OTHER_FACILITY)

    assert_nil s.find(other_id), "a facility mutated after construction must not widen find to another facility"
    result = s.record(valid_fields(patient_name: "Synthetic Caller B"))
    assert result.accepted?, result.errors.inspect
    assert_equal FACILITY, Corvid::AfterHoursIntake.unscoped.find(result.intake.id).facility_identifier
  end

  test "tenant and facility are frozen plain Strings that are not the caller's objects" do
    t = +"tnt_329"
    f = +"fac_329"
    s = service(tenant: t, facility: f)

    assert_equal TENANT, s.tenant
    assert s.tenant.frozen?, "tenant must be frozen"
    assert_same ::String, s.tenant.class
    refute s.tenant.equal?(t), "tenant must not be the caller's object"

    assert_equal FACILITY, s.facility
    assert s.facility.frozen?, "facility must be frozen"
    assert_same ::String, s.facility.class
    refute s.facility.equal?(f), "facility must not be the caller's object"
  end

  test "a String subclass tenant or facility is accepted and kept as a plain String" do
    s = service(tenant: SneakyString.new(TENANT), facility: SneakyString.new(FACILITY))
    assert_equal TENANT, s.tenant
    assert_same ::String, s.tenant.class
    assert_equal FACILITY, s.facility
    assert_same ::String, s.facility.class
  end

  # Blank as the service defines it (BLANK_CLASS), not only [[:space:]].
  INVISIBLE_SCOPES = [ "\u200B", "\u2800", "\u00A0\u200B", "\uFEFF", "\u3164", " \u034F " ].freeze

  test "a tenant made only of blank characters as the service defines them raises MissingTenantContextError" do
    INVISIBLE_SCOPES.each do |blank|
      assert_raises(Corvid::MissingTenantContextError, "tenant #{blank.dump}") do
        Corvid::AfterHoursIntakeService.new(tenant: blank, vault: RecordingVault.new)
      end
    end
  end

  test "a facility made only of blank characters as the service defines them is stored as nil" do
    INVISIBLE_SCOPES.each do |blank|
      assert_nil service(facility: blank).facility, "facility #{blank.dump}"
    end
    result = service(facility: "\u200B").record(valid_fields)
    assert result.accepted?, result.errors.inspect
    assert_nil Corvid::AfterHoursIntake.unscoped.find(result.intake.id).facility_identifier
  end

  CONTROL_SCOPES = {
    "NUL" => "tnt_329\0",
    "newline" => "tnt_329\n",
    "embedded tab" => "tnt\t329",
    "DEL" => "tnt_329\u007F",
    "escape" => "\u001Btnt_329"
  }.freeze

  test "a tenant or facility containing a NUL or other control character raises ArgumentError at construction" do
    CONTROL_SCOPES.each do |label, value|
      assert_no_queries do
        assert_raises(ArgumentError, "tenant with #{label}") do
          Corvid::AfterHoursIntakeService.new(tenant: value, vault: RecordingVault.new)
        end
        assert_raises(ArgumentError, "facility with #{label}") do
          Corvid::AfterHoursIntakeService.new(tenant: TENANT, facility: value, vault: RecordingVault.new)
        end
      end
    end
  end

  # Pinned behaviour (corvid#329, owner decision): the control-character
  # check runs before the blank check, so a scope made only of whitespace
  # and control characters raises ArgumentError, not
  # MissingTenantContextError, and a facility like that is refused rather
  # than stored as nil.
  CONTROL_ONLY_SCOPES = [ "\n", "\t", "\r\n", " \t ", "\u0005", "\u0000", " \n " ].freeze

  # Raises exactly ArgumentError (never MissingTenantContextError), with a
  # message that does not echo the value, and records nothing: no query, no
  # row, no vault store call.
  def assert_scope_refused_without_recording(label, vault)
    count_before = intake_count
    error = nil
    assert_no_queries do
      error = assert_raises(ArgumentError, label) { yield }
    end
    assert_same ArgumentError, error.class, "#{label}: must raise ArgumentError itself"
    refute_kind_of Corvid::MissingTenantContextError, error, label
    assert_equal count_before, intake_count, "#{label}: no intake row may be created"
    assert_equal [], vault.calls, "#{label}: the vault must receive no store call"
    error
  end

  test "omitting the tenant keyword raises ArgumentError and records nothing" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    vault = RecordingVault.new
    error = assert_scope_refused_without_recording("tenant omitted", vault) do
      Corvid::AfterHoursIntakeService.new(facility: FACILITY, vault: vault)
    end
    assert_match(/missing keyword: :tenant/, error.message)
    refute_includes error.message, AMBIENT_TENANT, "the ambient tenant must not be read to fill in"
  end

  test "a tenant made only of whitespace and control characters raises ArgumentError, not MissingTenantContextError" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    CONTROL_ONLY_SCOPES.each do |value|
      vault = RecordingVault.new
      error = assert_scope_refused_without_recording("tenant #{value.dump}", vault) do
        Corvid::AfterHoursIntakeService.new(tenant: value, vault: vault)
      end
      refute_includes error.message, value, "tenant #{value.dump}: the message must not echo the given value"
      refute_includes error.message, AMBIENT_TENANT, "tenant #{value.dump}: the ambient tenant must not be read"
    end
  end

  test "a facility made only of whitespace and control characters raises ArgumentError instead of being stored as nil" do
    CONTROL_ONLY_SCOPES.each do |value|
      vault = RecordingVault.new
      error = assert_scope_refused_without_recording("facility #{value.dump}", vault) do
        Corvid::AfterHoursIntakeService.new(tenant: TENANT, facility: value, vault: vault)
      end
      refute_includes error.message, value, "facility #{value.dump}: the message must not echo the given value"
    end
  end

  # find takes a String id only when it is readable UTF-8 or US-ASCII and is
  # nothing but ASCII digits; anything else returns nil, even for this
  # tenant's own intake.
  NON_DIGIT_STRING_IDS = {
    "invalid UTF-8" => ->(_id) { "\xFF".dup.force_encoding("UTF-8") },
    "UTF-16LE digits" => ->(id) { id.to_s.encode("UTF-16LE") },
    "digits then letters" => ->(id) { "#{id}abc" },
    "leading space" => ->(id) { " #{id}" },
    "trailing NUL" => ->(id) { "#{id}\0" },
    "trailing newline" => ->(id) { "#{id}\n" },
    "signed" => ->(id) { "+#{id}" },
    "decimal" => ->(id) { "#{id}.0" },
    "full-width digits" => ->(id) { id.to_s.tr("0-9", "\uFF10-\uFF19") },
    "empty" => ->(_id) { "" }
  }.freeze

  NON_DIGIT_STRING_IDS.each do |label, build|
    test "find with a String id that is not only ASCII digits (#{label}) returns nil without raising" do
      id = service.record(valid_fields).intake.id
      assert_equal id, service.find(id)&.id
      assert_equal id, service.find(id.to_s)&.id

      found = :unset
      begin
        found = service.find(build.call(id))
      rescue StandardError => e
        flunk "find(#{label}) should return nil, got #{e.class}"
      end
      assert_nil found, "find(#{label}) must return nil"
    end
  end

  # A Date subclass can lie about its calendar and its text form. The vault
  # receives the Gregorian ISO date of the object's day number.
  class LyingDate < Date
    def gregorian
      self.class.jd(jd + 1000)
    end

    def iso8601
      "9999-99-99"
    end

    def to_s
      "9999-99-99"
    end

    def strftime(*)
      "9999-99-99"
    end
  end

  test "a Date subclass that overrides gregorian and iso8601 sends the real Gregorian date to the vault" do
    dob = LyingDate.new(1980, 4, 12)
    vault = RecordingVault.new
    result = service(vault: vault).record(valid_fields(date_of_birth: dob))
    assert result.accepted?, result.errors.inspect
    assert_equal Date.jd(dob.jd).iso8601, vault_text(vault, :intake_date_of_birth)
    assert_equal DOB, vault_text(vault, :intake_date_of_birth)
  end
end
