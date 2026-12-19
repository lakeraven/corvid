# frozen_string_literal: true

require "test_helper"

# corvid#147 (slice 1): whether a provider is credentialed with a payer on a
# day. Fails closed: a missing or unverified fact is "could not determine",
# never credentialed. Synthetic 9-prefixed NPIs only.
class Corvid::ProviderCredentialStatusTest < ActiveSupport::TestCase
  include ActiveSupport::Testing::TimeHelpers

  TENANT = "tnt_147"
  OTHER_TENANT = "tnt_147_other"
  PROVIDER = "prov_147_s"
  PAYER = "payer_147_s"
  OTHER_PAYER = "payer_147_other"
  VALID_NPI = "9000000015"
  BAD_CHECK_DIGIT_NPI = "9000000016"
  EFFECTIVE = Date.new(2026, 1, 1)
  EXPIRES = Date.new(2026, 12, 31)
  AS_OF = Date.new(2026, 1, 10)
  VERIFIED = Date.new(2025, 12, 1)
  ON = Date.new(2026, 6, 1)
  FAR_EXPIRES = Date.new(2099, 12, 31)

  REASONS = %i[
    credentialed no_record future_record npi_unverified npi_invalid not_enrolled not_yet_effective expired
  ].freeze
  COULD_NOT_DETERMINE = %i[no_record future_record npi_unverified npi_invalid].freeze
  NOT_CREDENTIALED = %i[not_enrolled not_yet_effective expired].freeze

  def record(**attrs)
    Corvid::ProviderCredential.new(
      {
        provider_identifier: PROVIDER,
        npi: VALID_NPI,
        payer_identifier: PAYER,
        enrollment_status: "enrolled",
        npi_verified_on: VERIFIED,
        effective_on: EFFECTIVE,
        expires_on: EXPIRES,
        as_of_on: AS_OF
      }.merge(attrs)
    ).tap(&:save!)
  end

  def insert_raw(**attrs)
    Corvid::ProviderCredential.insert_all([
      {
        tenant_identifier: TENANT,
        provider_identifier: PROVIDER,
        npi: VALID_NPI,
        payer_identifier: PAYER,
        enrollment_status: "enrolled",
        npi_verified_on: VERIFIED,
        effective_on: EFFECTIVE,
        expires_on: EXPIRES,
        as_of_on: AS_OF
      }.merge(attrs)
    ])
  end

  def status(provider: PROVIDER, payer: PAYER, on: ON)
    Corvid::ProviderCredential.status_for(provider_identifier: provider, payer_identifier: payer, on: on)
  end

  def assert_status(result, reason)
    assert_kind_of Corvid::ProviderCredential::Status, result
    assert_equal reason, result.reason
    if reason == :credentialed
      assert_equal true, result.credentialed?, "expected credentialed for #{reason}"
      assert_equal :credentialed, result.determination
    else
      assert_equal false, result.credentialed?, "expected not credentialed for #{reason}"
      expected = COULD_NOT_DETERMINE.include?(reason) ? :could_not_determine : :not_credentialed
      assert_equal expected, result.determination, "determination for #{reason}"
    end
  end

  # -- the credentialed case ------------------------------------------------

  test "an enrolled verified in-window record with a valid npi is credentialed" do
    with_tenant(TENANT) do
      record
      assert_status status, :credentialed
    end
  end

  test "credentialed on effective_on and on expires_on, both ends inclusive" do
    with_tenant(TENANT) do
      record
      assert_status status(on: EFFECTIVE), :credentialed
      assert_status status(on: EXPIRES), :credentialed
    end
  end

  test "a single-day window is credentialed on that day only" do
    with_tenant(TENANT) do
      day = Date.new(2026, 3, 15)
      record(effective_on: day, expires_on: day)
      assert_status status(on: day), :credentialed
      assert_status status(on: day - 1), :not_yet_effective
      assert_status status(on: day + 1), :expired
    end
  end

  # -- absence of data: could not determine ---------------------------------

  test "no record is could_not_determine, never credentialed" do
    with_tenant(TENANT) do
      assert_status status, :no_record
    end
  end

  test "a record for the same provider with a different payer never credentials this payer" do
    with_tenant(TENANT) do
      record(payer_identifier: OTHER_PAYER)
      assert_status status(payer: PAYER), :no_record
      assert_status status(payer: OTHER_PAYER), :credentialed
    end
  end

  test "a record for a different provider with this payer never credentials this provider" do
    with_tenant(TENANT) do
      record(provider_identifier: "prov_147_other")
      assert_status status(provider: PROVIDER), :no_record
    end
  end

  test "a terminated record with the other payer does not affect this payer" do
    with_tenant(TENANT) do
      record(payer_identifier: PAYER, as_of_on: Date.new(2026, 1, 10))
      record(payer_identifier: OTHER_PAYER, enrollment_status: "terminated", as_of_on: Date.new(2026, 2, 10))
      assert_status status(payer: PAYER), :credentialed
      assert_status status(payer: OTHER_PAYER), :not_enrolled
    end
  end

  test "another tenant's enrolled record is no_record here" do
    with_tenant(OTHER_TENANT) { record }
    with_tenant(TENANT) do
      assert_status status, :no_record
    end
  end

  test "an enrolled record with nil npi_verified_on is npi_unverified" do
    with_tenant(TENANT) do
      record(npi_verified_on: nil)
      assert_status status, :npi_unverified
    end
  end

  test "a stored npi that fails the check digit is npi_invalid and not credentialed" do
    with_tenant(TENANT) do
      insert_raw(npi: BAD_CHECK_DIGIT_NPI)
      assert_equal 1, Corvid::ProviderCredential.count
      assert_status status, :npi_invalid
    end
  end

  # -- determined no ---------------------------------------------------------

  test "pending denied and terminated records are not_enrolled" do
    with_tenant(TENANT) do
      %w[pending denied terminated].each_with_index do |state, i|
        provider = "prov_147_ne_#{i}"
        record(provider_identifier: provider, enrollment_status: state)
        assert_status status(provider: provider), :not_enrolled
      end
    end
  end

  test "the day after expires_on is expired" do
    with_tenant(TENANT) do
      record
      assert_status status(on: EXPIRES + 1), :expired
      assert_status status(on: EXPIRES + 400), :expired
    end
  end

  test "the day before effective_on is not_yet_effective" do
    with_tenant(TENANT) do
      record
      assert_status status(on: EFFECTIVE - 1), :not_yet_effective
    end
  end

  # -- current record --------------------------------------------------------

  test "a later terminated record overrides an earlier enrolled record" do
    with_tenant(TENANT) do
      record(as_of_on: Date.new(2026, 1, 10))
      record(enrollment_status: "terminated", as_of_on: Date.new(2026, 3, 1))
      assert_status status, :not_enrolled
    end
  end

  test "the latest as_of_on wins regardless of insertion order" do
    with_tenant(TENANT) do
      record(enrollment_status: "terminated", as_of_on: Date.new(2026, 3, 1))
      record(as_of_on: Date.new(2026, 1, 10))
      assert_status status, :not_enrolled
    end
  end

  test "a later enrolled record supersedes an earlier terminated record" do
    with_tenant(TENANT) do
      record(enrollment_status: "terminated", as_of_on: Date.new(2026, 1, 10))
      record(as_of_on: Date.new(2026, 3, 1))
      assert_status status, :credentialed
    end
  end

  test "a later unverified record is not rescued by an earlier verified one" do
    with_tenant(TENANT) do
      record(as_of_on: Date.new(2026, 1, 10))
      record(npi_verified_on: nil, as_of_on: Date.new(2026, 3, 1))
      assert_status status, :npi_unverified
    end
  end

  test "a later record with an invalid npi is not rescued by an earlier valid one" do
    with_tenant(TENANT) do
      record(as_of_on: Date.new(2026, 1, 10))
      insert_raw(npi: BAD_CHECK_DIGIT_NPI, as_of_on: Date.new(2026, 3, 1))
      assert_status status, :npi_invalid
    end
  end

  test "a later record with an earlier window is not rescued by an earlier record covering the day" do
    with_tenant(TENANT) do
      record(as_of_on: Date.new(2026, 1, 10))
      record(effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 12, 31), as_of_on: Date.new(2026, 3, 1))
      assert_status status, :expired
    end
  end

  test "on an as_of_on tie the highest id wins" do
    with_tenant(TENANT) do
      tie = Date.new(2026, 2, 1)
      first = record(as_of_on: tie)
      second = record(enrollment_status: "terminated", as_of_on: tie)
      assert_operator second.id, :>, first.id
      assert_status status, :not_enrolled

      other = "prov_147_tie_b"
      a = record(provider_identifier: other, enrollment_status: "terminated", as_of_on: tie)
      b = record(provider_identifier: other, as_of_on: tie)
      assert_operator b.id, :>, a.id
      assert_status status(provider: other), :credentialed
    end
  end

  # -- reason and determination are closed sets ------------------------------

  test "every reason maps to exactly one determination and only credentialed is credentialed" do
    with_tenant(TENANT) do
      scenarios = {
        credentialed: -> { record(provider_identifier: "prov_147_m1") },
        no_record: -> { },
        npi_unverified: -> { record(provider_identifier: "prov_147_m3", npi_verified_on: nil) },
        npi_invalid: -> { insert_raw(provider_identifier: "prov_147_m4", npi: BAD_CHECK_DIGIT_NPI) },
        not_enrolled: -> { record(provider_identifier: "prov_147_m5", enrollment_status: "denied") },
        not_yet_effective: -> { record(provider_identifier: "prov_147_m6", effective_on: ON + 1, expires_on: EXPIRES) },
        expired: -> { record(provider_identifier: "prov_147_m7", effective_on: EFFECTIVE, expires_on: ON - 1) },
        future_record: -> {
          remove_created_at_checks
          insert_raw(provider_identifier: "prov_147_m8", as_of_on: Date.current + 3650, expires_on: FAR_EXPIRES)
        }
      }
      assert_equal REASONS.sort, scenarios.keys.sort
      providers = {
        credentialed: "prov_147_m1", no_record: "prov_147_m2", npi_unverified: "prov_147_m3",
        npi_invalid: "prov_147_m4", not_enrolled: "prov_147_m5", not_yet_effective: "prov_147_m6",
        expired: "prov_147_m7", future_record: "prov_147_m8"
      }
      scenarios.each_value(&:call)
      scenarios.each_key do |reason|
        result = status(provider: providers.fetch(reason))
        assert_instance_of Symbol, result.reason
        assert_includes REASONS, result.reason
        assert_includes %i[credentialed not_credentialed could_not_determine], result.determination
        assert_status result, reason
      end
    end
  end

  # -- arguments fail closed -------------------------------------------------

  test "on: that is not a Date raises ArgumentError" do
    with_tenant(TENANT) do
      record
      [
        nil,
        "2026-06-01",
        Time.utc(2026, 6, 1),
        DateTime.new(2026, 6, 1),
        Time.zone.local(2026, 6, 1),
        20_260_601,
        :today
      ].each do |bad|
        assert_raises(ArgumentError, "on: #{bad.class} should raise") { status(on: bad) }
      end
    end
  end

  test "provider_identifier and payer_identifier that are not non-blank Strings raise ArgumentError" do
    with_tenant(TENANT) do
      record
      [ nil, "", "   ", 147, :prov_147_s, [ PROVIDER ] ].each do |bad|
        assert_raises(ArgumentError, "provider #{bad.inspect} should raise") { status(provider: bad) }
        assert_raises(ArgumentError, "payer #{bad.inspect} should raise") { status(payer: bad) }
      end
    end
  end

  test "the ArgumentError message does not echo the value passed" do
    with_tenant(TENANT) do
      err = assert_raises(ArgumentError) { status(on: "2026-06-01") }
      refute_includes err.message, "2026-06-01"

      err = assert_raises(ArgumentError) { status(on: Time.utc(2026, 6, 1, 7, 8, 9)) }
      refute_includes err.message, "2026"
      refute_includes err.message, "07:08:09"

      err = assert_raises(ArgumentError) { status(provider: :prov_147_secret) }
      refute_includes err.message, "prov_147_secret"

      err = assert_raises(ArgumentError) { status(payer: 987_654_321) }
      refute_includes err.message, "987654321"

      err = assert_raises(ArgumentError) { status(payer: [ "payer_147_secret" ]) }
      refute_includes err.message, "payer_147_secret"
    end
  end

  test "the ArgumentError message is fixed, not built from the argument" do
    with_tenant(TENANT) do
      first = assert_raises(ArgumentError) { status(provider: :prov_147_x) }.message
      second = assert_raises(ArgumentError) { status(provider: 12_345) }.message
      assert_equal first, second
    end
  end

  test "an identifier in an invalid encoding or with a NUL byte raises the fixed ArgumentError" do
    with_tenant(TENANT) do
      record
      fixed = assert_raises(ArgumentError) { status(provider: 12_345) }.message
      invalid_encoding = "#{PROVIDER}\xFF".dup.force_encoding(Encoding::UTF_8)
      refute_predicate invalid_encoding, :valid_encoding?
      [ invalid_encoding, "#{PROVIDER}\u0000" ].each_with_index do |bad, i|
        err = assert_raises(ArgumentError, "provider case #{i} should raise") { status(provider: bad) }
        assert_equal fixed, err.message, "provider case #{i} message"
        err = assert_raises(ArgumentError, "payer case #{i} should raise") { status(payer: bad) }
        assert_equal fixed, err.message, "payer case #{i} message"
      end
    end
  end

  # -- date bounds (round 2) ----------------------------------------------------

  test "a far-future as_of_on typo cannot hide a later termination" do
    with_tenant(TENANT) do
      typo = Corvid::ProviderCredential.new(
        provider_identifier: PROVIDER, npi: VALID_NPI, payer_identifier: PAYER,
        enrollment_status: "enrolled", npi_verified_on: AS_OF,
        effective_on: EFFECTIVE, expires_on: EXPIRES, as_of_on: Date.new(2062, 1, 10)
      )
      refute typo.save
      record(enrollment_status: "terminated", as_of_on: Date.new(2026, 3, 1))
      assert_status status, :not_enrolled
    end
  end

  test "a day before npi_verified_on is npi_unverified and the verification day may be credentialed" do
    with_tenant(TENANT) do
      verified = Date.new(2026, 3, 1)
      record(npi_verified_on: verified, as_of_on: verified)
      assert_status status(on: verified - 1), :npi_unverified
      assert_status status(on: EFFECTIVE), :npi_unverified
      assert_status status(on: verified), :credentialed
      assert_status status(on: verified + 1), :credentialed
    end
  end

  # -- rows written past validations, and on: forms (round 3) -------------------

  def insert_future(**attrs)
    insert_raw(as_of_on: Date.current + 3650, expires_on: FAR_EXPIRES, **attrs)
  end

  test "a raw future as_of_on row cannot hide a later validly saved termination" do
    with_tenant(TENANT) do
      remove_created_at_checks
      insert_future
      record(enrollment_status: "terminated", as_of_on: Date.new(2026, 3, 1))
      assert_equal 2, Corvid::ProviderCredential.count
      assert_status status, :future_record
    end
  end

  test "a raw future current row is future_record and does not fall back to an older credentialed row" do
    with_tenant(TENANT) do
      record(as_of_on: Date.new(2026, 1, 10))
      assert_status status, :credentialed
      remove_created_at_checks
      insert_future(enrollment_status: "terminated")
      assert_status status, :future_record
      assert_status status(on: EFFECTIVE), :future_record
    end
  end

  test "future_record is checked after no_record and before every other reason" do
    with_tenant(TENANT) do
      remove_created_at_checks
      insert_future(npi: BAD_CHECK_DIGIT_NPI, npi_verified_on: nil, enrollment_status: "denied",
                    effective_on: Date.new(2030, 1, 1))
      assert_status status, :future_record
      assert_status status(provider: "prov_147_absent"), :no_record
    end
  end

  test "a current row with as_of_on today is not a future_record" do
    with_tenant(TENANT) do
      record(as_of_on: Date.current, expires_on: FAR_EXPIRES)
      assert_status status, :credentialed
    end
  end

  test "on: a Julian, proleptic-Gregorian, or fractional-day Date raises the fixed ArgumentError" do
    with_tenant(TENANT) do
      record
      fixed = assert_raises(ArgumentError) { status(provider: 12_345) }.message
      {
        "Julian" => Date.new(2026, 2, 20, Date::JULIAN),
        "proleptic Gregorian" => Date.new(2026, 6, 1, Date::GREGORIAN),
        "fractional day" => Date.new(2026, 6, 1) + Rational(1, 2)
      }.each do |label, bad|
        assert_instance_of Date, bad
        err = assert_raises(ArgumentError, "on: #{label} should raise") { status(on: bad) }
        assert_equal fixed, err.message, "on: #{label} message"
      end
    end
  end

  test "an identifier in a non-UTF-8 encoding raises the fixed ArgumentError" do
    with_tenant(TENANT) do
      record
      fixed = assert_raises(ArgumentError) { status(provider: 12_345) }.message
      utf16 = PROVIDER.encode(Encoding::UTF_16LE)
      assert_predicate utf16, :valid_encoding?
      err = assert_raises(ArgumentError, "provider UTF-16LE should raise") { status(provider: utf16) }
      assert_equal fixed, err.message
      err = assert_raises(ArgumentError, "payer UTF-16LE should raise") { status(payer: PAYER.encode(Encoding::UTF_16LE)) }
      assert_equal fixed, err.message
    end
  end

  # -- as_of_on later than the row's own created_at day (round 4) ---------------

  # Models a row written before the created_at CHECK existed. The DDL rolls
  # back with the test transaction.
  def remove_created_at_checks
    connection = Corvid::ProviderCredential.connection
    table = Corvid::ProviderCredential.table_name
    connection.check_constraints(table).select { |c| c.expression.include?("created_at") }.each do |check|
      connection.remove_check_constraint(table, name: check.name)
    end
  end

  test "a row whose as_of_on is after its own created_at day stays future_record and never falls back" do
    with_tenant(TENANT) do
      travel_to Time.zone.local(2026, 12, 19, 12)
      remove_created_at_checks
      insert_raw(
        as_of_on: Date.new(2027, 3, 1), effective_on: EFFECTIVE, expires_on: FAR_EXPIRES,
        created_at: Time.utc(2026, 12, 19, 12), updated_at: Time.utc(2026, 12, 19, 12)
      )

      travel_to Time.zone.local(2027, 1, 15, 12)
      record(enrollment_status: "terminated", as_of_on: Date.new(2027, 1, 15))
      assert_equal 2, Corvid::ProviderCredential.count

      travel_to Time.zone.local(2027, 1, 20, 12)
      assert_status status(on: Date.new(2027, 1, 20)), :future_record

      travel_to Time.zone.local(2027, 3, 2, 12)
      assert_status status(on: Date.new(2027, 3, 2)), :future_record

      travel_to Time.zone.local(2028, 3, 2, 12)
      assert_status status(on: Date.new(2028, 3, 2)), :future_record
    end
  end

  test "a row validly saved with as_of_on today is still credentialed the next day and a year later" do
    with_tenant(TENANT) do
      travel_to Time.zone.local(2026, 12, 19, 12)
      record(as_of_on: Date.current, expires_on: FAR_EXPIRES)
      late = "prov_147_late"
      travel_to Time.zone.local(2026, 12, 19, 23, 59)
      record(provider_identifier: late, as_of_on: Date.current, expires_on: FAR_EXPIRES)
      assert_status status(on: Date.new(2026, 12, 19)), :credentialed
      assert_status status(provider: late, on: Date.new(2026, 12, 19)), :credentialed

      travel_to Time.zone.local(2026, 12, 20, 0, 1)
      assert_status status(on: Date.new(2026, 12, 20)), :credentialed
      assert_status status(provider: late, on: Date.new(2026, 12, 20)), :credentialed

      travel_to Time.zone.local(2027, 12, 19, 12)
      assert_status status(on: Date.new(2027, 12, 19)), :credentialed
      assert_status status(provider: late, on: Date.new(2027, 12, 19)), :credentialed
    end
  end

  test "a row saved with as_of_on today in a zone ahead of or behind UTC is not flagged" do
    { "Pacific/Auckland" => 8, "Pacific/Honolulu" => 23 }.each_with_index do |(zone, hour), i|
      Time.use_zone(zone) do
        with_tenant(TENANT) do
          provider = "prov_147_zone_#{i}"
          travel_to Time.zone.local(2026, 12, 19, hour)
          record(provider_identifier: provider, as_of_on: Date.current, expires_on: FAR_EXPIRES)
          assert_status status(provider: provider, on: Date.new(2026, 12, 19)), :credentialed

          travel_to Time.zone.local(2026, 12, 20, hour)
          assert_status status(provider: provider, on: Date.new(2026, 12, 20)), :credentialed

          travel_to Time.zone.local(2027, 12, 19, hour)
          assert_status status(provider: provider, on: Date.new(2027, 12, 19)), :credentialed
          travel_back
        end
      end
    end
  end

  # -- the caller's relation is not inherited ----------------------------------

  def seed_enrolled_then_terminated
    record(as_of_on: Date.new(2026, 1, 10))
    record(enrollment_status: "terminated", as_of_on: Date.new(2026, 3, 1))
  end

  def status_on(relation)
    relation.status_for(provider_identifier: PROVIDER, payer_identifier: PAYER, on: ON)
  end

  test "a where relation does not skip the current row" do
    with_tenant(TENANT) do
      seed_enrolled_then_terminated
      assert_status status, :not_enrolled
      assert_status status_on(Corvid::ProviderCredential.where(enrollment_status: "enrolled")), :not_enrolled
      assert_status status_on(Corvid::ProviderCredential.where(as_of_on: ..Date.new(2026, 2, 1))), :not_enrolled
    end
  end

  test "an ordered relation does not change which row is current" do
    with_tenant(TENANT) do
      seed_enrolled_then_terminated
      assert_status status_on(Corvid::ProviderCredential.order(:id)), :not_enrolled
      assert_status status_on(Corvid::ProviderCredential.order(as_of_on: :asc)), :not_enrolled
    end
  end

  test "inside unscoped with a tenant set, another tenant's row is still invisible" do
    with_tenant(OTHER_TENANT) { record }
    with_tenant(TENANT) do
      result = Corvid::ProviderCredential.unscoped { status }
      assert_status result, :no_record
    end
  end

  test "inside unscoped without tenant context status_for raises" do
    with_tenant(OTHER_TENANT) { record }
    result = nil
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::ProviderCredential.unscoped { result = status }
    end
    assert_nil result
  end

  # -- tenant context ---------------------------------------------------------

  test "without tenant context the query raises and never returns a status" do
    with_tenant(TENANT) { record }
    result = nil
    assert_raises(Corvid::MissingTenantContextError) { result = status }
    assert_nil result
  end
end
