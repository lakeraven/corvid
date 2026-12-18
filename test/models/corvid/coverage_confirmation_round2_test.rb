# frozen_string_literal: true

require "test_helper"

# corvid#963, review round 2: dates outside 1900-01-01..2199-12-31 are
# refused by the models and the database on both confirmation tables, and
# the append-only audit table cannot be overwritten through upsert.
class Corvid::CoverageConfirmationRound2Test < ActiveSupport::TestCase
  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"
  FACILITY = "fac_963"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)
  BEFORE_RANGE = Date.new(1899, 12, 31)
  AFTER_RANGE = Date.new(2200, 1, 1)
  FIRST_DAY = Date.new(1900, 1, 1)
  LAST_DAY = Date.new(2199, 12, 31)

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

  def in_savepoint(&block)
    ActiveRecord::Base.transaction(requires_new: true, &block)
  end

  def audit_record(**attrs)
    Corvid::TenantContext.with_tenant(TENANT) do
      Corvid::CoverageConfirmation.new(confirmation_row(**attrs).except(:created_at, :updated_at)).tap(&:valid?)
    end
  end

  def build_line(referral, **attrs)
    Corvid::TenantContext.with_tenant(TENANT) do
      Corvid::PrcReferralServiceLine.new(
        { prc_referral: referral, facility_identifier: FACILITY, service_code: "SVC963",
          service_from: FROM, service_through: THROUGH }.merge(attrs)
      )
    end
  end

  # -- service_date range on the audit row ---------------------------------------

  test "the model refuses an audit service_date outside the usable range" do
    [ BEFORE_RANGE, AFTER_RANGE ].each do |date|
      row = audit_record(service_date: date)
      refute row.errors.empty?, "#{date} should be refused"
      assert row.errors[:service_date].any?
    end
  end

  test "the model accepts the first and last usable days and a nil service_date" do
    [ FIRST_DAY, LAST_DAY, nil ].each do |date|
      row = audit_record(service_date: date)
      assert row.errors.empty?, "#{date.inspect} should be accepted: #{row.errors.full_messages}"
    end
  end

  test "the database refuses an audit service_date outside the usable range" do
    [ BEFORE_RANGE, AFTER_RANGE ].each do |date|
      assert_raises(ActiveRecord::CheckViolation) do
        in_savepoint { Corvid::CoverageConfirmation.insert_all([ confirmation_row(service_date: date) ]) }
      end
    end
    assert_equal 0, Corvid::CoverageConfirmation.unscoped.count
  end

  test "the database accepts the first and last usable days and a null service_date" do
    Corvid::CoverageConfirmation.insert_all([
      confirmation_row(service_date: FIRST_DAY),
      confirmation_row(service_date: LAST_DAY),
      confirmation_row(service_date: nil)
    ])
    assert_equal 3, Corvid::CoverageConfirmation.unscoped.count
  end

  # -- service line span range ---------------------------------------------------

  test "the model refuses a service line span outside the usable range" do
    referral = make_referral
    refute build_line(referral, service_from: BEFORE_RANGE).valid?
    refute build_line(referral, service_through: AFTER_RANGE).valid?
    refute build_line(referral, service_from: AFTER_RANGE, service_through: AFTER_RANGE).valid?
    refute build_line(referral, service_from: BEFORE_RANGE, service_through: BEFORE_RANGE).valid?
  end

  test "the model accepts a service line spanning the whole usable range" do
    referral = make_referral
    line = build_line(referral, service_from: FIRST_DAY, service_through: LAST_DAY)
    assert line.valid?, line.errors.full_messages.inspect
  end

  test "the database refuses a service line span outside the usable range" do
    referral = make_referral
    [
      { service_from: BEFORE_RANGE },
      { service_through: AFTER_RANGE },
      { service_from: AFTER_RANGE, service_through: AFTER_RANGE },
      { service_from: BEFORE_RANGE, service_through: BEFORE_RANGE }
    ].each do |overrides|
      assert_raises(ActiveRecord::CheckViolation, overrides.inspect) do
        in_savepoint { Corvid::PrcReferralServiceLine.insert_all([ line_row(referral, **overrides) ]) }
      end
    end
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
  end

  test "the database accepts a service line spanning the whole usable range" do
    referral = make_referral
    Corvid::PrcReferralServiceLine.insert_all([ line_row(referral, service_from: FIRST_DAY, service_through: LAST_DAY) ])
    assert_equal 1, Corvid::PrcReferralServiceLine.unscoped.count
  end

  # -- append-only: no upsert ----------------------------------------------------

  test "upsert on the audit table raises ReadOnlyRecord and overwrites nothing" do
    Corvid::CoverageConfirmation.insert_all([ confirmation_row ])
    existing = Corvid::CoverageConfirmation.unscoped.first

    assert_raises(ActiveRecord::ReadOnlyRecord) do
      Corvid::CoverageConfirmation.upsert(
        confirmation_row(id: existing.id, tenant_identifier: OTHER_TENANT, answer: "covered", reason: "authorized")
      )
    end
    assert_equal [ [ TENANT, "could_not_determine" ] ],
      Corvid::CoverageConfirmation.unscoped.pluck(:tenant_identifier, :answer)
  end

  test "upsert_all on the audit table raises ReadOnlyRecord and overwrites nothing" do
    Corvid::CoverageConfirmation.insert_all([ confirmation_row ])
    existing = Corvid::CoverageConfirmation.unscoped.first

    assert_raises(ActiveRecord::ReadOnlyRecord) do
      Corvid::CoverageConfirmation.upsert_all([
        confirmation_row(id: existing.id, tenant_identifier: OTHER_TENANT, answer: "covered", reason: "authorized")
      ])
    end
    assert_equal [ [ TENANT, "could_not_determine" ] ],
      Corvid::CoverageConfirmation.unscoped.pluck(:tenant_identifier, :answer)
  end

  test "upsert on the audit table raises ReadOnlyRecord even for a new row" do
    assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::CoverageConfirmation.upsert(confirmation_row) }
    assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::CoverageConfirmation.upsert_all([ confirmation_row ]) }
    assert_equal 0, Corvid::CoverageConfirmation.unscoped.count
  end

  test "upsert is refused on service lines too (round 3)" do
    referral = make_referral
    assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::PrcReferralServiceLine.upsert(line_row(referral)) }
    assert_raises(ActiveRecord::ReadOnlyRecord) do
      Corvid::PrcReferralServiceLine.upsert_all([ line_row(referral, service_code: "SVC964") ])
    end
    assert_equal 0, Corvid::PrcReferralServiceLine.unscoped.count
  end
end
