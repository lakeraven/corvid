# frozen_string_literal: true

require "test_helper"
require_relative "../../support/prc_service_line_fixtures"

# corvid#963: the service and date span a PRC referral asks for / authorizes.
# Coverage confirmation matches on these rows, so a malformed span must be
# refused by the model and by the database (no silent widening of coverage).
class Corvid::PrcReferralServiceLineTest < ActiveSupport::TestCase
  include PrcServiceLineFixtures

  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"
  FACILITY = "fac_963"
  FROM = SERVICE_FROM
  THROUGH = SERVICE_THROUGH
  BEFORE_RANGE = Date.new(1899, 12, 31)
  AFTER_RANGE = Date.new(2200, 1, 1)
  FIRST_DAY = Date.new(1900, 1, 1)
  LAST_DAY = Date.new(2199, 12, 31)

  NON_ASCII_COMPATIBLE_ENCODINGS = %w[
    UTF-16LE UTF-16BE UTF-32LE UTF-32BE UTF-16 UTF-32 ISO-2022-JP IBM037
  ].freeze
  # Non-ASCII text whose Unicode case folding would yield a valid ASCII code.
  FOLDS_TO_ASCII = [ "\u017Fvc963", "\u0131cd10", "a\u00DF" ].freeze
  # Transcoder output that reports valid_encoding? and an ASCII-compatible
  # encoding, yet raises ArgumentError from String#strip and String#upcase.
  # Built with encode; force_encoding of the same bytes does not reproduce it.
  BROKEN_BIG5_FAMILY = [
    "SVC\u00e9".encode("Big5-HKSCS"),
    "SVC\u00e9".encode("Big5-UAO"),
    "\u00e9".encode("CP951"),
    "A\uE311".encode("CP950")
  ].freeze

  def referral(tenant: TENANT)
    make_service_line_referral(tenant, facility: FACILITY)
  end

  def line(ref, **overrides)
    Corvid::PrcReferralServiceLine.new(
      {
        prc_referral: ref,
        facility_identifier: FACILITY,
        service_code: "SVC963",
        service_from: FROM,
        service_through: THROUGH
      }.merge(overrides)
    )
  end

  def row_attributes(ref, **overrides)
    service_line_row(ref, **overrides)
  end

  def add_line(ref, code: "SVC963")
    with_tenant(TENANT) { line(ref, service_code: code).tap(&:save!) }
  end

  def build_line(ref, **attrs)
    with_tenant(TENANT) { line(ref, **attrs) }
  end

  # A refused statement aborts the test transaction; a savepoint keeps the
  # next statement usable.
  def in_savepoint(&block)
    ActiveRecord::Base.transaction(requires_new: true, &block)
  end

  test "uses the corvid_prc_referral_service_lines table and is tenant scoped" do
    assert_equal "corvid_prc_referral_service_lines", Corvid::PrcReferralServiceLine.table_name
    assert_includes Corvid::PrcReferralServiceLine.ancestors, Corvid::TenantScoped
  end

  test "belongs to a prc referral" do
    reflection = Corvid::PrcReferralServiceLine.reflect_on_association(:prc_referral)
    assert reflection, "expected belongs_to :prc_referral"
    assert_equal :belongs_to, reflection.macro
  end

  test "valid with all fields" do
    ref = referral
    with_tenant(TENANT) do
      service_line = line(ref)
      assert service_line.valid?, service_line.errors.full_messages.inspect
      service_line.save!
      assert_equal TENANT, service_line.reload.tenant_identifier
      assert_equal ref.id, service_line.prc_referral_id
    end
  end

  test "invalid without service_code" do
    ref = referral
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        refute line(ref, service_code: blank).valid?, "expected #{blank.inspect} service_code to be invalid"
      end
    end
  end

  test "invalid without service_from" do
    ref = referral
    with_tenant(TENANT) do
      refute line(ref, service_from: nil).valid?
    end
  end

  test "invalid without service_through" do
    ref = referral
    with_tenant(TENANT) do
      refute line(ref, service_through: nil).valid?
    end
  end

  test "invalid without a referral" do
    with_tenant(TENANT) do
      refute line(nil).valid?
    end
  end

  test "invalid when service_through is before service_from; same day is valid" do
    ref = referral
    with_tenant(TENANT) do
      refute line(ref, service_from: THROUGH, service_through: THROUGH - 1).valid?
      same_day = line(ref, service_from: FROM, service_through: FROM)
      assert same_day.valid?, same_day.errors.full_messages.inspect
    end
  end

  test "invalid when its tenant differs from its referral's tenant" do
    ref = referral(tenant: TENANT)
    with_tenant(TENANT) do
      mismatched = line(ref, tenant_identifier: OTHER_TENANT)
      refute mismatched.valid?
    end
  end

  test "database refuses a blank service_code via insert_all" do
    ref = referral
    assert_raises(ActiveRecord::StatementInvalid) do
      Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, service_code: "") ])
    end
  end

  test "database refuses a whitespace-only service_code via update_columns" do
    ref = referral
    with_tenant(TENANT) do
      service_line = line(ref)
      service_line.save!
      assert_raises(ActiveRecord::StatementInvalid) { service_line.update_columns(service_code: "   ") }
    end
  end

  test "database refuses service_through before service_from via insert_all" do
    ref = referral
    assert_raises(ActiveRecord::StatementInvalid) do
      Corvid::PrcReferralServiceLine.insert_all(
        [ row_attributes(ref, service_from: THROUGH, service_through: THROUGH - 1) ]
      )
    end
  end

  test "database refuses service_through before service_from via update_columns" do
    ref = referral
    with_tenant(TENANT) do
      service_line = line(ref)
      service_line.save!
      assert_raises(ActiveRecord::StatementInvalid) do
        service_line.update_columns(service_through: FROM - 1)
      end
    end
  end

  test "database refuses a null prc_referral_id" do
    ref = referral
    assert_raises(ActiveRecord::NotNullViolation) do
      Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, prc_referral_id: nil) ])
    end
  end

  test "database refuses a null service_from" do
    ref = referral
    assert_raises(ActiveRecord::NotNullViolation) do
      Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, service_from: nil) ])
    end
  end

  test "database refuses a null service_through" do
    ref = referral
    assert_raises(ActiveRecord::NotNullViolation) do
      Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, service_through: nil) ])
    end
  end

  # -- service code shape --------------------------------------------------------

  test "the database refuses a service line code that is not code-shaped" do
    ref = referral
    [ "Testy Quill", "S" * 17, ".SVC" ].each do |bad|
      assert_raises(ActiveRecord::StatementInvalid, bad.inspect) do
        in_savepoint { Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, service_code: bad) ]) }
      end
    end
  end

  # insert_all applies the model's normalization (strip, upcase), so raw SQL
  # shows the constraint itself refuses a lower-case or padded code.
  test "the database itself refuses a lower-case or padded service line code" do
    ref = referral
    connection = ActiveRecord::Base.connection
    [ "svc963", "SVC963 ", " SVC963" ].each do |bad|
      sql = ActiveRecord::Base.sanitize_sql_array([
        "INSERT INTO corvid_prc_referral_service_lines " \
        "(tenant_identifier, prc_referral_id, service_code, service_from, service_through, created_at, updated_at) " \
        "VALUES (?, ?, ?, ?, ?, now(), now())", TENANT, ref.id, bad, FROM, THROUGH
      ])
      assert_raises(ActiveRecord::StatementInvalid, bad.inspect) { in_savepoint { connection.execute(sql) } }
    end
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
  end

  test "the service line model refuses a code that is not code-shaped and normalizes case and spaces" do
    ref = referral
    with_tenant(TENANT) do
      bad = Corvid::PrcReferralServiceLine.new(
        prc_referral: ref, service_code: "Testy Quill", service_from: FROM, service_through: THROUGH
      )
      refute bad.valid?
      assert bad.errors[:service_code].any?

      good = add_line(ref, code: " svc-963.1 ")
      assert_equal "SVC-963.1", good.reload.service_code
    end
  end

  test "a service code in a non-ASCII-compatible encoding is refused without raising" do
    assert Corvid::PrcReferralServiceLine.service_code?("SVC963")

    ref = referral
    NON_ASCII_COMPATIBLE_ENCODINGS.each do |encoding|
      code = "SVC963".encode(encoding)
      assert code.valid_encoding?, "#{encoding} fixture should be validly encoded"

      assert_equal false, Corvid::PrcReferralServiceLine.service_code?(code), "#{encoding} code must not be code-shaped"

      with_tenant(TENANT) do
        service_line = build_line(ref, service_code: code)
        assert_equal false, service_line.valid?, "#{encoding} line must be invalid"
        assert service_line.errors[:service_code].any?, "#{encoding} line must have a service_code error"
      end
    end
  end

  test "a service line with a non-ASCII-compatible service code is not saved" do
    ref = referral
    NON_ASCII_COMPATIBLE_ENCODINGS.each do |encoding|
      with_tenant(TENANT) do
        service_line = build_line(ref, service_code: "SVC963".encode(encoding))
        assert_equal false, service_line.save, "#{encoding} line must not save"
        assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
      end
    end
  end

  test "an empty UTF-16 service code is refused without raising" do
    ref = referral
    code = "".encode("UTF-16")
    with_tenant(TENANT) do
      service_line = build_line(ref, service_code: code)
      assert_equal false, service_line.valid?
      assert service_line.errors[:service_code].any?
      assert_equal false, service_line.save
    end
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
  end

  test "non-ASCII text that case-folds to an ASCII code is refused and not saved" do
    ref = referral
    FOLDS_TO_ASCII.each do |text|
      with_tenant(TENANT) do
        service_line = build_line(ref, service_code: text)
        assert_equal false, service_line.valid?, "#{text.inspect} must not become a code"
        assert service_line.errors[:service_code].any?, "#{text.inspect} must have a service_code error"
        assert_equal false, service_line.save, "#{text.inspect} must not save"
      end
    end
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
  end

  test "Big5-family strings that report valid but break strip and upcase are refused without raising" do
    ref = referral
    BROKEN_BIG5_FAMILY.each do |text|
      assert_equal false, Corvid::PrcReferralServiceLine.service_code?(text),
                   "#{text.inspect} must not be a service code"
      with_tenant(TENANT) do
        service_line = build_line(ref, service_code: text)
        assert_equal false, service_line.valid?, "#{text.inspect} must not validate"
        assert service_line.errors[:service_code].any?, "#{text.inspect} must have a service_code error"
        assert_equal false, service_line.save, "#{text.inspect} must not save"
      end
    end
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
  end

  # -- span within the usable dates ------------------------------------------------

  test "the model refuses a service line span outside the usable range" do
    ref = referral
    refute build_line(ref, service_from: BEFORE_RANGE).valid?
    refute build_line(ref, service_through: AFTER_RANGE).valid?
    refute build_line(ref, service_from: AFTER_RANGE, service_through: AFTER_RANGE).valid?
    refute build_line(ref, service_from: BEFORE_RANGE, service_through: BEFORE_RANGE).valid?
  end

  test "the model accepts a service line spanning the whole usable range" do
    ref = referral
    service_line = build_line(ref, service_from: FIRST_DAY, service_through: LAST_DAY)
    assert service_line.valid?, service_line.errors.full_messages.inspect
  end

  test "the database refuses a service line span outside the usable range" do
    ref = referral
    [
      { service_from: BEFORE_RANGE },
      { service_through: AFTER_RANGE },
      { service_from: AFTER_RANGE, service_through: AFTER_RANGE },
      { service_from: BEFORE_RANGE, service_through: BEFORE_RANGE }
    ].each do |overrides|
      assert_raises(ActiveRecord::CheckViolation, overrides.inspect) do
        in_savepoint { Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, **overrides) ]) }
      end
    end
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
  end

  test "the database accepts a service line spanning the whole usable range" do
    ref = referral
    Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, service_from: FIRST_DAY, service_through: LAST_DAY) ])
    assert_equal 1, Corvid::PrcReferralServiceLine.unscoped.count
  end

  # -- destroy policy ---------------------------------------------------------------

  test "destroying a referral with only service lines removes them" do
    ref = referral
    add_line(ref)
    add_line(ref, code: "SVC964")

    assert with_tenant(TENANT) { ref.destroy }
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
    refute Corvid::PrcReferral.unscoped.exists?(ref.id)
  end

  test "destroying a case whose referral has only service lines removes them" do
    ref = referral
    add_line(ref)

    assert with_tenant(TENANT) { ref.case.destroy }
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
    refute Corvid::PrcReferral.unscoped.exists?(ref.id)
  end

  # -- tenant on the bulk path ---------------------------------------------------------
  # insert_all skips model validations, so the database itself must tie a
  # line's tenant to its referral's and refuse a blank tenant.

  test "database refuses a line whose tenant differs from its referral's via insert_all" do
    other = referral(tenant: OTHER_TENANT)
    [ nil, TENANT ].each do |ambient|
      assert_raises(ActiveRecord::InvalidForeignKey, ambient.inspect) do
        in_savepoint do
          write = -> { Corvid::PrcReferralServiceLine.insert_all([ row_attributes(other, tenant_identifier: TENANT) ]) }
          ambient ? with_tenant(ambient, &write) : write.call
        end
      end
    end
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
  end

  test "database refuses moving a line to another tenant's referral via update_columns" do
    ref = referral
    other = referral(tenant: OTHER_TENANT)
    with_tenant(TENANT) do
      service_line = add_line(ref)
      assert_raises(ActiveRecord::InvalidForeignKey) do
        in_savepoint { service_line.update_columns(prc_referral_id: other.id) }
      end
    end
    assert_equal [ [ TENANT, ref.id ] ],
      Corvid::PrcReferralServiceLine.unscoped.pluck(:tenant_identifier, :prc_referral_id)
  end

  test "database refuses a blank or whitespace-only tenant via insert_all" do
    ref = referral
    [ "", "   " ].each do |blank|
      assert_raises(ActiveRecord::StatementInvalid, blank.inspect) do
        in_savepoint do
          Corvid::PrcReferralServiceLine.insert_all([ row_attributes(ref, tenant_identifier: blank) ])
        end
      end
    end
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
  end
end
