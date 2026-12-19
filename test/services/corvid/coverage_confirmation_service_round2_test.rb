# frozen_string_literal: true

require "test_helper"

# corvid#963, review round 2: a Date outside 1900-01-01..2199-12-31 is not a
# usable service date or date of birth, so it answers incomplete_request
# instead of raising from the database; and a refused audit insert is
# attributable to the insert, not to the determination.
class Corvid::CoverageConfirmationServiceRound2Test < ActiveSupport::TestCase
  TENANT = "tnt_963"
  FACILITY = "fac_963"
  SERVICE = "SVC963"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)
  SERVICE_DATE = Date.new(2026, 7, 15)
  AUTH = "AUTH-963-0001"
  PATIENT = "pat_963_a"
  PATIENT_NAME = "Testy Quill"
  DOB = Date.new(1980, 3, 14)

  UNUSABLE_DATES = {
    "far future" => Date.new(6_000_000, 1, 1),
    "far past" => Date.new(-5000, 1, 1),
    "the day before 1900" => Date.new(1899, 12, 31),
    "the day after 2199" => Date.new(2200, 1, 1)
  }.freeze

  class CountingAdapter
    attr_reader :calls

    def initialize(inner)
      @inner = inner
      @calls = 0
    end

    def search_patients(query)
      @calls += 1
      @inner.search_patients(query)
    end
  end

  setup do
    @adapter = CountingAdapter.new(Corvid::Adapters::MockAdapter.new)
    @adapter.instance_variable_get(:@inner).add_patient(PATIENT, display_name: PATIENT_NAME, dob: DOB)
  end

  def make_referral(from: FROM, through: THROUGH)
    Corvid::TenantContext.with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY, status: "active")
      referral = Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY, status: "authorized", authorization_number: AUTH
      )
      Corvid::PrcReferralServiceLine.create!(
        prc_referral: referral, facility_identifier: FACILITY, service_code: SERVICE,
        service_from: from, service_through: through
      )
      referral
    end
  end

  def confirm(**overrides)
    Corvid::CoverageConfirmationService.new(tenant: TENANT, adapter: @adapter).confirm(
      **{ requested_by: "usr_963_clerk", requesting_organization: "org_963_facility",
          service_code: SERVICE, service_date: SERVICE_DATE }.merge(overrides)
    )
  end

  def answer_of(result) = [ result.answer, result.reason ]

  def audit_count = Corvid::CoverageConfirmation.unscoped.count

  def last_audit = Corvid::CoverageConfirmation.unscoped.order(:id).last

  # -- 1. unusable service dates -------------------------------------------------

  UNUSABLE_DATES.each do |label, date|
    test "authorization path: a #{label} service_date answers incomplete_request with one audit row" do
      make_referral
      result = confirm(authorization_number: AUTH, service_date: date)

      assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result)
      assert_nil result.authorization_number
      assert_equal 1, audit_count
      assert_nil last_audit.service_date
      assert_equal "incomplete_request", last_audit.reason
    end

    test "authorization path: a #{label} service_date with no record answers incomplete_request" do
      result = confirm(authorization_number: "AUTH-963-NONE", service_date: date)

      assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result)
      assert_equal 1, audit_count
      assert_nil last_audit.service_date
    end

    test "patient path: a #{label} service_date answers incomplete_request without an adapter call" do
      make_referral
      result = confirm(patient_name: PATIENT_NAME, date_of_birth: DOB, service_date: date)

      assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result)
      assert_equal 0, @adapter.calls
      assert_equal 1, audit_count
      assert_nil last_audit.service_date
    end

    test "patient path: a #{label} date_of_birth answers incomplete_request without an adapter call" do
      make_referral
      result = confirm(patient_name: PATIENT_NAME, date_of_birth: date)

      assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result)
      assert_equal 0, @adapter.calls
      assert_equal 1, audit_count
      assert_equal "patient_and_date_of_birth", last_audit.lookup_method
      assert_equal SERVICE_DATE, last_audit.service_date
    end
  end

  test "the first and last usable days are usable service dates" do
    first = Date.new(1900, 1, 1)
    last = Date.new(2199, 12, 31)
    make_referral(from: first, through: last)

    [ first, last ].each do |date|
      result = confirm(authorization_number: AUTH, service_date: date)
      assert_equal [ :covered, :authorized ], answer_of(result)
      assert_equal date, last_audit.service_date
    end
  end

  test "a date_of_birth on the first usable day is usable" do
    first = Date.new(1900, 1, 1)
    @adapter.instance_variable_get(:@inner).add_patient("pat_963_b", display_name: "Quilla Testa", dob: first)
    result = confirm(patient_name: "Quilla Testa", date_of_birth: first)

    assert_equal [ :could_not_determine, :no_record ], answer_of(result)
    # The date is usable, so the adapter is searched: once per word of the name.
    assert_equal 2, @adapter.calls
  end

  # -- 3. a refused audit insert is attributable to the insert ------------------

  test "a refused audit insert raises, leaves no audit row, after the determination ran" do
    make_referral
    connection = ActiveRecord::Base.connection
    connection.execute(<<~SQL)
      CREATE FUNCTION corvid_test_963_r2_refuse_audit() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'audit write refused for test';
      END;
      $$ LANGUAGE plpgsql;
    SQL
    connection.execute(<<~SQL)
      CREATE TRIGGER corvid_test_963_r2_refuse_audit
      BEFORE INSERT ON corvid_coverage_confirmations
      FOR EACH ROW EXECUTE FUNCTION corvid_test_963_r2_refuse_audit();
    SQL

    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      statements << payload[:sql]
    end
    result = nil
    error = begin
      assert_raises(ActiveRecord::StatementInvalid) { result = confirm(authorization_number: AUTH) }
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    assert_nil result
    assert_match(/audit write refused for test/, error.message)
    assert statements.any? { |sql| sql.include?("corvid_prc_referral_service_lines") },
      "the determination should have matched service lines before the audit insert"
    assert statements.any? { |sql| sql.match?(/INSERT INTO "corvid_coverage_confirmations"/) },
      "the audit insert should have been attempted"
    assert_equal 0, audit_count
  end
end
