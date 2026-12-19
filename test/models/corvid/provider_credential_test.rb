# frozen_string_literal: true

require "test_helper"

# corvid#147 (slice 1): one recorded credentialing fact for a provider with a
# payer. Append-only, tenant-scoped, codes and opaque tokens only. Synthetic
# 9-prefixed NPIs; none is issued to a real provider.
class Corvid::ProviderCredentialTest < ActiveSupport::TestCase
  TENANT = "tnt_147"
  OTHER_TENANT = "tnt_147_other"
  VALID_NPI = "9000000015"
  OTHER_VALID_NPI = "9123456789"
  BAD_CHECK_DIGIT_NPI = "9000000016"
  EFFECTIVE = Date.new(2026, 1, 1)
  EXPIRES = Date.new(2026, 12, 31)
  AS_OF = Date.new(2026, 1, 10)

  REQUIRED = %i[
    provider_identifier npi payer_identifier enrollment_status
    effective_on expires_on as_of_on
  ].freeze

  def build_credential(**attrs)
    Corvid::ProviderCredential.new(
      {
        provider_identifier: "prov_147_a",
        npi: VALID_NPI,
        payer_identifier: "payer_147_a",
        enrollment_status: "enrolled",
        npi_verified_on: AS_OF,
        effective_on: EFFECTIVE,
        expires_on: EXPIRES,
        as_of_on: AS_OF
      }.merge(attrs)
    )
  end

  def record(**attrs)
    build_credential(**attrs).tap(&:save!)
  end

  def raw_row(overrides = {})
    {
      tenant_identifier: TENANT,
      provider_identifier: "prov_147_raw",
      npi: VALID_NPI,
      payer_identifier: "payer_147_raw",
      enrollment_status: "enrolled",
      npi_verified_on: AS_OF,
      effective_on: EFFECTIVE,
      expires_on: EXPIRES,
      as_of_on: AS_OF
    }.merge(overrides)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  # -- constants and schema -------------------------------------------------

  test "enrollment statuses are exactly the slice's code list" do
    assert_equal %w[enrolled pending denied terminated], Corvid::ProviderCredential::ENROLLMENT_STATUSES
    assert_predicate Corvid::ProviderCredential::ENROLLMENT_STATUSES, :frozen?
  end

  test "table is corvid_provider_credentials with the pinned columns" do
    assert_equal "corvid_provider_credentials", Corvid::ProviderCredential.table_name
    expected = %w[
      id tenant_identifier provider_identifier npi payer_identifier
      enrollment_status npi_verified_on effective_on expires_on as_of_on
      created_at updated_at
    ]
    assert_equal expected.sort, Corvid::ProviderCredential.column_names.sort
  end

  test "date columns are dates" do
    cols = Corvid::ProviderCredential.columns_hash
    %w[npi_verified_on effective_on expires_on as_of_on].each do |c|
      assert_equal :date, cols.fetch(c).type, c
    end
  end

  test "there is no free-text column, so no new PHI surface" do
    names = Corvid::ProviderCredential.column_names
    forbidden = %w[notes note reason rationale name comment description detail text]
    forbidden.each do |word|
      assert names.none? { |n| n.include?(word) }, "column containing #{word.inspect} found in #{names.inspect}"
    end
    string_columns = Corvid::ProviderCredential.columns.select { |c| %i[string text].include?(c.type) }.map(&:name)
    allowed = %w[tenant_identifier provider_identifier npi payer_identifier enrollment_status]
    assert_equal [], string_columns - allowed
  end

  test "required columns are NOT NULL and npi_verified_on is nullable" do
    cols = Corvid::ProviderCredential.columns_hash
    %w[tenant_identifier provider_identifier npi payer_identifier enrollment_status effective_on expires_on as_of_on].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    assert_equal true, cols.fetch("npi_verified_on").null, "npi_verified_on should be nullable"
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::ProviderCredential.first }
    assert_raises(Corvid::MissingTenantContextError) { Corvid::ProviderCredential.count }
  end

  # -- recording ------------------------------------------------------------

  test "records a credential with every pinned field" do
    with_tenant(TENANT) do
      credential = record(
        provider_identifier: "prov_147_rec",
        npi: OTHER_VALID_NPI,
        payer_identifier: "payer_147_rec",
        enrollment_status: "pending",
        npi_verified_on: Date.new(2026, 2, 3),
        effective_on: Date.new(2026, 2, 1),
        expires_on: Date.new(2027, 1, 31),
        as_of_on: Date.new(2026, 2, 3)
      )
      credential.reload
      assert_equal TENANT, credential.tenant_identifier
      assert_equal "prov_147_rec", credential.provider_identifier
      assert_equal OTHER_VALID_NPI, credential.npi
      assert_equal "payer_147_rec", credential.payer_identifier
      assert_equal "pending", credential.enrollment_status
      assert_equal Date.new(2026, 2, 3), credential.npi_verified_on
      assert_equal Date.new(2026, 2, 1), credential.effective_on
      assert_equal Date.new(2027, 1, 31), credential.expires_on
      assert_equal Date.new(2026, 2, 3), credential.as_of_on
    end
  end

  test "credentials take the current tenant when none is given" do
    with_tenant(TENANT) do
      assert_equal TENANT, record.tenant_identifier
    end
  end

  test "every enrollment status is accepted" do
    with_tenant(TENANT) do
      Corvid::ProviderCredential::ENROLLMENT_STATUSES.each_with_index do |status, i|
        assert record(provider_identifier: "prov_147_st_#{i}", enrollment_status: status).persisted?, status
      end
    end
  end

  test "every synthetic valid npi is accepted" do
    with_tenant(TENANT) do
      %w[9000000015 9000000023 9000000031 9123456789 9876543213].each_with_index do |npi, i|
        assert record(provider_identifier: "prov_147_npi_#{i}", npi: npi).persisted?, npi
      end
    end
  end

  test "nil npi_verified_on is stored as not verified" do
    with_tenant(TENANT) do
      credential = record(npi_verified_on: nil)
      assert_nil credential.reload.npi_verified_on
    end
  end

  test "expires_on equal to effective_on is accepted" do
    with_tenant(TENANT) do
      assert record(effective_on: EFFECTIVE, expires_on: EFFECTIVE).persisted?
    end
  end

  # -- validations ----------------------------------------------------------

  test "each required field is required" do
    with_tenant(TENANT) do
      REQUIRED.each do |attr|
        credential = build_credential(attr => nil)
        refute credential.save, "#{attr} nil should be refused"
        assert credential.errors[attr].any?, "#{attr} should carry an error"
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "a credential without tenant context is not saved" do
    assert_raises(Corvid::MissingTenantContextError) { build_credential.save }
    assert_equal 0, Corvid::ProviderCredential.unscoped.count
  end

  test "an unknown enrollment_status is invalid and not saved" do
    with_tenant(TENANT) do
      [ "active", "ENROLLED", "enrolled ", "", "credentialed" ].each do |bad|
        credential = build_credential(enrollment_status: bad)
        refute credential.save, "#{bad.inspect} should be refused"
        assert credential.errors[:enrollment_status].any?
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "an npi with a wrong check digit is a validation error" do
    with_tenant(TENANT) do
      credential = build_credential(npi: BAD_CHECK_DIGIT_NPI)
      refute credential.save
      assert credential.errors[:npi].any?
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "an npi of the wrong shape is a validation error" do
    with_tenant(TENANT) do
      [ "900000001", "90000000150", "900000001A", " 9000000015", "9000000015\n", "" ].each do |bad|
        credential = build_credential(npi: bad)
        refute credential.save, "#{bad.inspect} should be refused"
        assert credential.errors[:npi].any?
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "an npi given as an Integer is refused rather than cast to a string" do
    with_tenant(TENANT) do
      credential = build_credential(npi: 9_000_000_015)
      refute credential.save
      assert credential.errors[:npi].any?
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "expires_on before effective_on is a validation error" do
    with_tenant(TENANT) do
      credential = build_credential(effective_on: Date.new(2026, 6, 2), expires_on: Date.new(2026, 6, 1))
      refute credential.save
      assert credential.errors[:expires_on].any?
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "provider_identifier and payer_identifier must be trimmed non-blank Strings" do
    with_tenant(TENANT) do
      %i[provider_identifier payer_identifier].each do |attr|
        [ "", "   ", " tok_147 ", "tok_147\n", "\ttok_147", 147, :tok_147, [ "tok_147" ] ].each do |bad|
          credential = build_credential(attr => bad)
          refute credential.save, "#{attr} #{bad.inspect} should be refused"
          assert credential.errors[attr].any?, "#{attr} #{bad.inspect} should carry an error"
        end
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "an identifier in an invalid or non-UTF-8 encoding or with a NUL byte is a validation error, never a raise" do
    bad_identifiers = {
      "invalid UTF-8" => "prov_147_enc\xFF".dup.force_encoding(Encoding::UTF_8),
      "UTF-16LE" => "prov_147_enc".encode(Encoding::UTF_16LE),
      "binary" => "prov_147_enc\xFF".b,
      "NUL byte" => "prov_147_enc\u0000x"
    }
    refute_predicate bad_identifiers.fetch("invalid UTF-8"), :valid_encoding?
    with_tenant(TENANT) do
      %i[provider_identifier payer_identifier].each do |attr|
        bad_identifiers.each do |label, bad|
          credential = build_credential(attr => bad)
          valid, saved = save_without_raising(credential, "#{attr} #{label}")
          refute valid, "#{attr} #{label} should be invalid"
          refute saved, "#{attr} #{label} should not be saved"
          assert credential.errors[attr].any?, "#{attr} #{label} should carry an error on #{attr}"
        end
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "an npi or enrollment_status in an invalid or non-UTF-8 encoding or with a NUL byte is a validation error, never a raise" do
    bad_values = {
      npi: {
        "invalid UTF-8" => "9000000015\xFF".dup.force_encoding(Encoding::UTF_8),
        "UTF-16LE" => VALID_NPI.encode(Encoding::UTF_16LE),
        "NUL byte" => "900000001\u00005"
      },
      enrollment_status: {
        "invalid UTF-8" => "enrolled\xFF".dup.force_encoding(Encoding::UTF_8),
        "UTF-16LE" => "enrolled".encode(Encoding::UTF_16LE),
        "NUL byte" => "enrolled\u0000"
      }
    }
    bad_values.each_value { |values| refute_predicate values.fetch("invalid UTF-8"), :valid_encoding? }
    with_tenant(TENANT) do
      bad_values.each do |attr, values|
        values.each do |label, bad|
          credential = build_credential(attr => bad)
          valid, saved = save_without_raising(credential, "#{attr} #{label}")
          refute valid, "#{attr} #{label} should be invalid"
          refute saved, "#{attr} #{label} should not be saved"
          assert credential.errors[attr].any?, "#{attr} #{label} should carry an error on #{attr}"
        end
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  # -- database constraints (bypass model validation) -----------------------

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      Corvid::ProviderCredential.insert_all([ raw_row ])
      assert_equal 1, Corvid::ProviderCredential.count
    end
  end

  test "the database accepts a ten-digit npi with a wrong check digit and a nil npi_verified_on" do
    with_tenant(TENANT) do
      Corvid::ProviderCredential.insert_all([ raw_row(provider_identifier: "prov_147_db_cd", npi: BAD_CHECK_DIGIT_NPI) ])
      Corvid::ProviderCredential.insert_all([ raw_row(provider_identifier: "prov_147_db_unv", npi_verified_on: nil) ])
      assert_equal 2, Corvid::ProviderCredential.count
    end
  end

  test "the database rejects an enrollment_status outside the set" do
    with_tenant(TENANT) do
      [ "active", "ENROLLED", "" ].each do |bad|
        assert_db_rejects { Corvid::ProviderCredential.insert_all([ raw_row(enrollment_status: bad) ]) }
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "the database rejects an npi that is not exactly ten ASCII digits" do
    full_width = "9000000015".chars.map { |c| (0xFF10 + c.to_i).chr(Encoding::UTF_8) }.join
    with_tenant(TENANT) do
      [ "900000001", "90000000150", "900000001A", " 900000001", "900000001 ", "9000000015\n", full_width ].each do |bad|
        assert_db_rejects { Corvid::ProviderCredential.insert_all([ raw_row(npi: bad) ]) }
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "the database rejects expires_on before effective_on and accepts them equal" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::ProviderCredential.insert_all([ raw_row(effective_on: Date.new(2026, 6, 2), expires_on: Date.new(2026, 6, 1)) ])
      end
      assert_equal 0, Corvid::ProviderCredential.count
      Corvid::ProviderCredential.insert_all([ raw_row(effective_on: Date.new(2026, 6, 1), expires_on: Date.new(2026, 6, 1)) ])
      assert_equal 1, Corvid::ProviderCredential.count
    end
  end

  test "the database rejects a blank provider_identifier or payer_identifier" do
    with_tenant(TENANT) do
      %i[provider_identifier payer_identifier].each do |attr|
        [ "", "   " ].each do |blank|
          assert_db_rejects { Corvid::ProviderCredential.insert_all([ raw_row(attr => blank) ]) }
        end
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "the database rejects a null in every NOT NULL column" do
    with_tenant(TENANT) do
      %i[provider_identifier npi payer_identifier enrollment_status effective_on expires_on as_of_on].each do |attr|
        assert_db_rejects { Corvid::ProviderCredential.insert_all([ raw_row(attr => nil) ]) }
      end
      assert_db_rejects { Corvid::ProviderCredential.unscoped.insert_all([ raw_row(tenant_identifier: nil) ]) }
      assert_equal 0, Corvid::ProviderCredential.unscoped.count
    end
  end

  # -- date bounds and forms (round 2) ---------------------------------------

  DATE_ATTRIBUTES = %i[npi_verified_on effective_on expires_on as_of_on].freeze

  # Each must be a validation error on the attribute, never a cast or a raise.
  BAD_DATE_VALUES = {
    "Integer" => 20_260_110,
    "locale string" => "01/02/2026",
    "Time" => Time.utc(2026, 1, 10),
    "zoned Time" => Time.utc(2026, 1, 10).in_time_zone,
    "DateTime" => DateTime.new(2026, 1, 10),
    "true" => true,
    "Symbol" => :"2026-01-10",
    "impossible ISO day" => "2026-02-30",
    "ISO with time" => "2026-01-10T00:00:00",
    "padded ISO" => " 2026-01-10",
    "fractional Date" => Date.new(2026, 1, 10) + Rational(1, 2),
    "Julian Date" => Date.new(2026, 1, 10, Date::JULIAN),
    "proleptic Gregorian Date" => Date.new(2026, 1, 10, Date::GREGORIAN)
  }.freeze

  def save_without_raising(credential, label)
    valid = credential.valid?
    saved = credential.save
    [ valid, saved ]
  rescue StandardError => e
    flunk "#{label} raised #{e.class} out of valid? or save"
  end

  test "as_of_on after today is a validation error and nothing is saved" do
    with_tenant(TENANT) do
      [ Date.current + 1, Date.new(2062, 1, 10) ].each do |future|
        credential = build_credential(as_of_on: future)
        refute credential.save, "as_of_on #{future.iso8601} should be refused"
        assert credential.errors[:as_of_on].any?, "as_of_on #{future.iso8601} should carry an error"
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "as_of_on before 2000-01-01 is a validation error and nothing is saved" do
    with_tenant(TENANT) do
      credential = build_credential(npi_verified_on: nil, as_of_on: Date.new(1999, 12, 31))
      refute credential.save
      assert credential.errors[:as_of_on].any?
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "as_of_on on 2000-01-01 and on today are accepted" do
    with_tenant(TENANT) do
      assert record(provider_identifier: "prov_147_floor", npi_verified_on: Date.new(2000, 1, 1),
                    as_of_on: Date.new(2000, 1, 1)).persisted?
      assert record(provider_identifier: "prov_147_today", as_of_on: Date.current).persisted?
    end
  end

  test "npi_verified_on after as_of_on is a validation error and nothing is saved" do
    with_tenant(TENANT) do
      [ AS_OF + 1, Date.new(2026, 12, 1) ].each do |later|
        credential = build_credential(npi_verified_on: later, as_of_on: AS_OF)
        refute credential.save, "npi_verified_on #{later.iso8601} should be refused"
        assert credential.errors[:npi_verified_on].any?
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "npi_verified_on before 2000-01-01 is a validation error and nothing is saved" do
    with_tenant(TENANT) do
      credential = build_credential(npi_verified_on: Date.new(1999, 12, 31))
      refute credential.save
      assert credential.errors[:npi_verified_on].any?
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "npi_verified_on equal to as_of_on is accepted" do
    with_tenant(TENANT) do
      assert record(npi_verified_on: AS_OF, as_of_on: AS_OF).persisted?
    end
  end

  test "a date given in any form other than a default-reform Date or an ISO day is a validation error" do
    with_tenant(TENANT) do
      DATE_ATTRIBUTES.each do |attr|
        BAD_DATE_VALUES.each do |label, bad|
          credential = build_credential(attr => bad)
          valid, saved = save_without_raising(credential, "#{attr} #{label}")
          refute valid, "#{attr} #{label} should be invalid"
          refute saved, "#{attr} #{label} should not be saved"
          assert credential.errors[attr].any?, "#{attr} #{label} should carry an error on #{attr}"
        end
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "a date String in an invalid or non-UTF-8 encoding is a validation error, never a raise" do
    bad_strings = {
      "invalid UTF-8" => "2026-01-10\xFF".dup.force_encoding(Encoding::UTF_8),
      "UTF-16LE" => "2026-01-10".encode(Encoding::UTF_16LE)
    }
    refute_predicate bad_strings.fetch("invalid UTF-8"), :valid_encoding?
    with_tenant(TENANT) do
      DATE_ATTRIBUTES.each do |attr|
        bad_strings.each do |label, bad|
          credential = build_credential(attr => bad)
          valid, saved = save_without_raising(credential, "#{attr} #{label}")
          refute valid, "#{attr} #{label} should be invalid"
          refute saved, "#{attr} #{label} should not be saved"
          assert credential.errors[attr].any?, "#{attr} #{label} should carry an error on #{attr}"
        end
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "calendar_date is nil for a String in an invalid or non-UTF-8 encoding and still parses a UTF-8 ISO day" do
    bad_strings = {
      "invalid UTF-8" => "2026-01-10\xFF".dup.force_encoding(Encoding::UTF_8),
      "UTF-16LE" => "2026-01-10".encode(Encoding::UTF_16LE),
      "UTF-32BE" => "2026-01-10".encode(Encoding::UTF_32BE)
    }
    refute_predicate bad_strings.fetch("invalid UTF-8"), :valid_encoding?
    assert_equal Date.new(2026, 1, 10), Corvid::ProviderCredential.calendar_date("2026-01-10")
    bad_strings.each do |label, bad|
      result = begin
        Corvid::ProviderCredential.calendar_date(bad)
      rescue StandardError => e
        flunk "calendar_date #{label} raised #{e.class}"
      end
      assert_nil result, "calendar_date #{label} should be nil"
    end
  end

  test "an ISO YYYY-MM-DD String for each date is accepted as that day" do
    with_tenant(TENANT) do
      credential = record(
        npi_verified_on: "2026-01-10", effective_on: "2026-01-01",
        expires_on: "2026-12-31", as_of_on: "2026-01-10"
      ).reload
      assert_equal AS_OF, credential.npi_verified_on
      assert_equal EFFECTIVE, credential.effective_on
      assert_equal EXPIRES, credential.expires_on
      assert_equal AS_OF, credential.as_of_on
    end
  end

  test "the database rejects as_of_on before 2000-01-01 and accepts 2000-01-01" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::ProviderCredential.insert_all([ raw_row(npi_verified_on: nil, as_of_on: Date.new(1999, 12, 31)) ])
      end
      assert_equal 0, Corvid::ProviderCredential.count
      Corvid::ProviderCredential.insert_all([ raw_row(npi_verified_on: nil, as_of_on: Date.new(2000, 1, 1)) ])
      assert_equal 1, Corvid::ProviderCredential.count
    end
  end

  test "the database rejects npi_verified_on after as_of_on and accepts them equal" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::ProviderCredential.insert_all([ raw_row(npi_verified_on: AS_OF + 1, as_of_on: AS_OF) ])
      end
      assert_db_rejects do
        Corvid::ProviderCredential.insert_all([ raw_row(npi_verified_on: Date.new(1999, 12, 31)) ])
      end
      assert_equal 0, Corvid::ProviderCredential.count
      Corvid::ProviderCredential.insert_all([ raw_row(npi_verified_on: AS_OF, as_of_on: AS_OF) ])
      assert_equal 1, Corvid::ProviderCredential.count
    end
  end

  test "the database rejects infinite dates" do
    with_tenant(TENANT) do
      DATE_ATTRIBUTES.each do |attr|
        %w[infinity -infinity].each do |infinite|
          assert_db_rejects { Corvid::ProviderCredential.insert_all([ raw_row(attr => infinite) ]) }
        end
      end
      assert_equal 0, Corvid::ProviderCredential.count
    end
  end

  test "the database rejects as_of_on more than one day after created_at and accepts one day of slack" do
    created = Time.utc(2026, 12, 19, 12)
    stamped = { created_at: created, updated_at: created }
    with_tenant(TENANT) do
      [ Date.new(2026, 12, 22), Date.new(2026, 12, 21) ].each do |late|
        assert_db_rejects { Corvid::ProviderCredential.insert_all([ raw_row(as_of_on: late, **stamped) ]) }
      end
      assert_equal 0, Corvid::ProviderCredential.count
      Corvid::ProviderCredential.insert_all([ raw_row(as_of_on: Date.new(2026, 12, 20), **stamped) ])
      assert_equal 1, Corvid::ProviderCredential.count
      assert_equal created, Corvid::ProviderCredential.first.created_at
    end
  end

  # -- append-only ----------------------------------------------------------

  test "a recorded credential cannot be updated" do
    with_tenant(TENANT) do
      credential = record(provider_identifier: "prov_147_imm")

      assert refused? { credential.update(enrollment_status: "terminated") }
      assert refused? { credential.update!(expires_on: Date.new(2030, 12, 31)) }
      credential.npi_verified_on = nil
      assert refused? { credential.save }

      fresh = Corvid::ProviderCredential.find(credential.id)
      assert_equal "enrolled", fresh.enrollment_status
      assert_equal EXPIRES, fresh.expires_on
      assert_equal AS_OF, fresh.npi_verified_on
    end
  end

  test "a recorded credential cannot be destroyed" do
    with_tenant(TENANT) do
      credential = record(provider_identifier: "prov_147_no_del")

      assert refused? { credential.destroy }
      assert refused? { credential.destroy! }
      assert Corvid::ProviderCredential.exists?(credential.id)
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "another tenant's credentials are invisible" do
    with_tenant(TENANT) { record(provider_identifier: "prov_147_iso") }

    with_tenant(OTHER_TENANT) do
      assert_equal 0, Corvid::ProviderCredential.count
      assert_empty Corvid::ProviderCredential.all.to_a
      refute Corvid::ProviderCredential.exists?(provider_identifier: "prov_147_iso")
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::ProviderCredential.count }
  end
end
