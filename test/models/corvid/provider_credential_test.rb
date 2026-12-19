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
