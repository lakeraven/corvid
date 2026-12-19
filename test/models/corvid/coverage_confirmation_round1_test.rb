# frozen_string_literal: true

require "test_helper"

# corvid#963, review round 1: the database refuses audit and service-line
# text that is not code- or identifier-shaped, so a bulk write cannot put a
# patient name in the append-only audit row; and destroying a referral never
# trips a foreign key on its service lines or confirmations.
class Corvid::CoverageConfirmationRound1Test < ActiveSupport::TestCase
  TENANT = "tnt_963"
  FACILITY = "fac_963"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)

  def make_referral
    Corvid::TenantContext.with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pat_963_a", facility_identifier: FACILITY)
      Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY, status: "authorized", authorization_number: "AUTH-963-0001"
      )
    end
  end

  def confirmation_row(**overrides)
    now = Time.current
    {
      tenant_identifier: TENANT, requested_by_identifier: "usr_963_clerk",
      requesting_organization_identifier: "org_963_facility", lookup_method: "unspecified",
      answer: "could_not_determine", reason: "incomplete_request", service_code: "SVC963",
      created_at: now, updated_at: now
    }.merge(overrides)
  end

  def line_row(referral, **overrides)
    now = Time.current
    {
      tenant_identifier: TENANT, facility_identifier: FACILITY, prc_referral_id: referral.id,
      service_code: "SVC963", service_from: FROM, service_through: THROUGH,
      created_at: now, updated_at: now
    }.merge(overrides)
  end

  def add_line(referral, code: "SVC963")
    Corvid::TenantContext.with_tenant(TENANT) do
      Corvid::PrcReferralServiceLine.create!(
        prc_referral: referral, facility_identifier: FACILITY, service_code: code,
        service_from: FROM, service_through: THROUGH
      )
    end
  end

  # A refused statement aborts the test transaction; a savepoint keeps the
  # next statement usable.
  def in_savepoint(&block)
    ActiveRecord::Base.transaction(requires_new: true, &block)
  end

  def add_confirmation(referral)
    Corvid::CoverageConfirmation.insert_all([ confirmation_row(prc_referral_id: referral.id) ])
  end

  # -- audit row check constraints ----------------------------------------------

  test "the database accepts a well-formed confirmation row" do
    Corvid::CoverageConfirmation.insert_all([ confirmation_row ])
    assert_equal 1, Corvid::CoverageConfirmation.unscoped.count
  end

  test "the database refuses a confirmation service_code that is not code-shaped" do
    [ "Testy Quill", "svc963", " SVC963", "S" * 17, "-SVC" ].each do |bad|
      assert_raises(ActiveRecord::StatementInvalid, bad.inspect) do
        in_savepoint { Corvid::CoverageConfirmation.insert_all([ confirmation_row(service_code: bad) ]) }
      end
    end
  end

  test "the database refuses a requested_by or requesting organization that is not identifier-shaped" do
    [ "Testy Quill", " usr", "u" * 65, "usr/963" ].each do |bad|
      assert_raises(ActiveRecord::StatementInvalid, bad.inspect) do
        in_savepoint { Corvid::CoverageConfirmation.insert_all([ confirmation_row(requested_by_identifier: bad) ]) }
      end
      assert_raises(ActiveRecord::StatementInvalid, bad.inspect) do
        in_savepoint { Corvid::CoverageConfirmation.insert_all([ confirmation_row(requesting_organization_identifier: bad) ]) }
      end
    end
    assert_equal 0, Corvid::CoverageConfirmation.unscoped.count
  end

  test "the database restricts reason to CoverageConfirmation::REASONS" do
    Corvid::CoverageConfirmation::REASONS.each do |reason|
      Corvid::CoverageConfirmation.insert_all([ confirmation_row(reason: reason) ])
    end
    [ "Testy Quill", "AUTHORIZED", "authorized " ].each do |bad|
      assert_raises(ActiveRecord::StatementInvalid, bad.inspect) do
        in_savepoint { Corvid::CoverageConfirmation.insert_all([ confirmation_row(reason: bad) ]) }
      end
    end
  end

  test "the model refuses a non-shaped service_code, requested_by and organization" do
    with_tenant(TENANT) do
      base = confirmation_row.except(:created_at, :updated_at)
      refute Corvid::CoverageConfirmation.new(base.merge(service_code: "Testy Quill")).valid?
      refute Corvid::CoverageConfirmation.new(base.merge(requested_by_identifier: "Testy Quill")).valid?
      refute Corvid::CoverageConfirmation.new(base.merge(requesting_organization_identifier: "o" * 65)).valid?
      assert Corvid::CoverageConfirmation.new(base).valid?
    end
  end

  # -- service line shape -------------------------------------------------------

  test "the database refuses a service line code that is not code-shaped" do
    referral = make_referral
    [ "Testy Quill", "S" * 17, ".SVC" ].each do |bad|
      assert_raises(ActiveRecord::StatementInvalid, bad.inspect) do
        in_savepoint { Corvid::PrcReferralServiceLine.insert_all([ line_row(referral, service_code: bad) ]) }
      end
    end
  end

  # insert_all applies the model's normalization (strip, upcase), so raw SQL
  # shows the constraint itself refuses a lower-case or padded code.
  test "the database itself refuses a lower-case or padded service line code" do
    referral = make_referral
    connection = ActiveRecord::Base.connection
    [ "svc963", "SVC963 ", " SVC963" ].each do |bad|
      sql = ActiveRecord::Base.sanitize_sql_array([
        "INSERT INTO corvid_prc_referral_service_lines " \
        "(tenant_identifier, prc_referral_id, service_code, service_from, service_through, created_at, updated_at) " \
        "VALUES (?, ?, ?, ?, ?, now(), now())", TENANT, referral.id, bad, FROM, THROUGH
      ])
      assert_raises(ActiveRecord::StatementInvalid, bad.inspect) { in_savepoint { connection.execute(sql) } }
    end
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
  end

  test "the service line model refuses a code that is not code-shaped and normalizes case and spaces" do
    referral = make_referral
    with_tenant(TENANT) do
      bad = Corvid::PrcReferralServiceLine.new(
        prc_referral: referral, service_code: "Testy Quill", service_from: FROM, service_through: THROUGH
      )
      refute bad.valid?
      assert bad.errors[:service_code].any?

      good = add_line(referral, code: " svc-963.1 ")
      assert_equal "SVC-963.1", good.reload.service_code
    end
  end

  # -- 2. destroy policy --------------------------------------------------------

  test "destroying a referral with only service lines removes them" do
    referral = make_referral
    add_line(referral)
    add_line(referral, code: "SVC964")

    assert with_tenant(TENANT) { referral.destroy }
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
    refute Corvid::PrcReferral.unscoped.exists?(referral.id)
  end

  test "destroying a referral with a confirmation row returns false and deletes nothing" do
    referral = make_referral
    add_line(referral)
    add_confirmation(referral)

    result = with_tenant(TENANT) { referral.destroy }
    refute result
    assert referral.errors.any?
    assert Corvid::PrcReferral.unscoped.exists?(referral.id)
    assert_equal 1, Corvid::PrcReferralServiceLine.unscoped.count
    assert_equal 1, Corvid::CoverageConfirmation.unscoped.count
  end

  test "destroying a case whose referral has only service lines removes them" do
    referral = make_referral
    add_line(referral)

    assert with_tenant(TENANT) { referral.case.destroy }
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
    refute Corvid::PrcReferral.unscoped.exists?(referral.id)
  end

  test "destroying a case whose referral has a confirmation deletes nothing and trips no foreign key" do
    referral = make_referral
    add_line(referral)
    add_confirmation(referral)

    # The referral's restrict refuses, so the case destroy returns false
    # and is rolled back.
    refute with_tenant(TENANT) { referral.case.destroy }
    assert Corvid::Case.unscoped.exists?(referral.case_id)
    assert Corvid::PrcReferral.unscoped.exists?(referral.id)
    assert_equal 1, Corvid::PrcReferralServiceLine.unscoped.count
    assert_equal 1, Corvid::CoverageConfirmation.unscoped.count
  end
end
