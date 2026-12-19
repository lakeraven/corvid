# frozen_string_literal: true

require "test_helper"

# corvid#963, review round 1: caller text that could carry PHI into the
# append-only audit row, closed cases, and cross-tenant case links.
class Corvid::CoverageConfirmationServiceRound1Test < ActiveSupport::TestCase
  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"
  FACILITY = "fac_963"
  SERVICE = "SVC963"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)
  SERVICE_DATE = Date.new(2026, 7, 15)
  AUTH = "AUTH-963-0001"
  PATIENT = "pat_963_a"
  PATIENT_NAME = "Testy Quill"
  DOB = Date.new(1980, 3, 14)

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
    @adapter = Corvid::Adapters::MockAdapter.new
    @adapter.add_patient(PATIENT, display_name: PATIENT_NAME, dob: DOB)
  end

  def make_case(tenant: TENANT, status: "active")
    Corvid::TenantContext.with_tenant(tenant) do
      Corvid::Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY, status: status)
    end
  end

  def make_referral(status: "authorized", auth: AUTH, kase: nil, case_status: "active")
    kase ||= make_case(status: case_status)
    Corvid::TenantContext.with_tenant(TENANT) do
      referral = Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY, status: status, authorization_number: auth
      )
      Corvid::PrcReferralServiceLine.create!(
        prc_referral: referral, facility_identifier: FACILITY, service_code: SERVICE,
        service_from: FROM, service_through: THROUGH
      )
      referral
    end
  end

  def confirm(adapter: @adapter, **overrides)
    Corvid::CoverageConfirmationService.new(tenant: TENANT, adapter: adapter).confirm(
      **{ requested_by: "usr_963_clerk", requesting_organization: "org_963_facility",
          service_code: SERVICE, service_date: SERVICE_DATE }.merge(overrides)
    )
  end

  def answer_of(result) = [ result.answer, result.reason ]

  def last_audit = Corvid::CoverageConfirmation.unscoped.order(:id).last

  def audit_count = Corvid::CoverageConfirmation.unscoped.count

  def assert_no_phi_in_audit(*values)
    last_audit.attributes.each_value do |stored|
      values.each { |value| refute_includes stored.to_s, value }
    end
  end

  # -- 1. service_code shape ----------------------------------------------------

  test "a service_code that is not a code answers incomplete_request and audits no service_code" do
    make_referral
    [ "Testy Quill", "SVC963 Testy", "-SVC963", ".SVC963", "SVC963_A", "SVC/963",
      "S" * 17, "SVC\n963", "ＳＶＣ963", "SVC963\0" ].each do |bad|
      result = confirm(authorization_number: AUTH, service_code: bad)
      assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result), bad.inspect
      assert_nil last_audit.service_code, bad.inspect
      assert_nil result.authorization_number
    end
  end

  test "a patient name passed as the service_code never reaches the audit row" do
    make_referral
    confirm(authorization_number: AUTH, service_code: "testy quill")
    assert_no_phi_in_audit("TESTY QUILL", "testy quill", "Testy Quill")
  end

  test "a service_code with invalid UTF-8 answers incomplete_request without raising" do
    make_referral
    result = confirm(authorization_number: AUTH, service_code: "SVC\xFF963".dup.force_encoding("UTF-8"))
    assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result)
    assert_nil last_audit.service_code
  end

  test "a code-shaped service_code with dots and hyphens up to 16 characters is accepted" do
    make_referral
    result = confirm(authorization_number: AUTH, service_code: " svc-963.1 ")
    assert_equal [ :could_not_determine, :no_matching_service ], answer_of(result)
    assert_equal "SVC-963.1", last_audit.service_code

    result = confirm(authorization_number: AUTH, service_code: "S" * 16)
    assert_equal [ :could_not_determine, :no_matching_service ], answer_of(result)
  end

  # -- 1. requested_by / requesting_organization shape --------------------------

  test "a requested_by that is not an identifier raises ArgumentError naming the argument only" do
    counting = CountingAdapter.new(@adapter)
    [ "Testy Quill", "usr 963", "-usr_963", "u" * 65, "usr_963\0", "usr_963/clerk",
      "usr\xFF963".dup.force_encoding("UTF-8") ].each do |bad|
      error = assert_raises(ArgumentError, bad.inspect) do
        confirm(adapter: counting, requested_by: bad, patient_name: PATIENT_NAME, date_of_birth: DOB)
      end
      assert_includes error.message, "requested_by"
      refute_includes error.message.b, bad.b
      refute_includes error.message, "Testy"
    end
    assert_equal 0, audit_count
    assert_equal 0, counting.calls
  end

  test "a requesting_organization that is not an identifier raises ArgumentError naming the argument only" do
    counting = CountingAdapter.new(@adapter)
    [ "Testy Quill Clinic", "o" * 65, "org_963\nx", "org_963;x",
      "org\xFF963".dup.force_encoding("UTF-8") ].each do |bad|
      error = assert_raises(ArgumentError, bad.inspect) do
        confirm(adapter: counting, requesting_organization: bad, patient_name: PATIENT_NAME, date_of_birth: DOB)
      end
      assert_includes error.message, "requesting_organization"
      refute_includes error.message, "Testy"
    end
    assert_equal 0, audit_count
    assert_equal 0, counting.calls
  end

  test "identifier-shaped callers with dots, colons, hyphens and underscores are accepted" do
    make_referral
    result = confirm(authorization_number: AUTH, requested_by: " usr_963:clerk.a-1 ",
                     requesting_organization: "o" * 64)
    assert_equal [ :covered, :authorized ], answer_of(result)
    assert_equal "usr_963:clerk.a-1", last_audit.requested_by_identifier
  end

  # -- 1. authorization_number / patient_name text ------------------------------

  test "an authorization number with invalid UTF-8 answers incomplete_request and is audited" do
    make_referral
    result = confirm(authorization_number: "AUTH-963-\xFF".dup.force_encoding("UTF-8"))
    assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result)
    assert_equal "authorization_number", last_audit.lookup_method
    assert_equal 1, audit_count
  end

  test "an authorization number containing NUL answers incomplete_request and is audited" do
    make_referral
    result = confirm(authorization_number: "#{AUTH}\0")
    assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result)
    assert_equal 1, audit_count
  end

  test "an authorization number longer than 64 characters answers incomplete_request" do
    make_referral
    result = confirm(authorization_number: "A" * 65)
    assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result)
    assert_equal 1, audit_count

    result = confirm(authorization_number: "A" * 64)
    assert_equal [ :could_not_determine, :no_record ], answer_of(result)
  end

  test "a patient name with invalid UTF-8 or NUL answers incomplete_request without an adapter call" do
    counting = CountingAdapter.new(@adapter)
    make_referral
    [ "Testy \xFFQuill".dup.force_encoding("UTF-8"), "Testy\0Quill" ].each do |bad|
      result = confirm(adapter: counting, patient_name: bad, date_of_birth: DOB)
      assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result)
      assert_equal "patient_and_date_of_birth", last_audit.lookup_method
    end
    assert_equal 2, audit_count
    assert_equal 0, counting.calls
  end

  # -- 3. a closed case is not a current authorization --------------------------

  test "an authorized referral on a closed case answers not_in_review" do
    make_referral(case_status: "closed")
    result = confirm(authorization_number: AUTH)
    assert_equal [ :could_not_determine, :not_in_review ], answer_of(result)
    assert_nil result.authorization_number
  end

  test "an authorized referral on an inactive case answers not_in_review" do
    make_referral(case_status: "inactive")
    assert_equal [ :could_not_determine, :not_in_review ], answer_of(confirm(authorization_number: AUTH))
  end

  test "an in-review referral on a closed case is not pending" do
    make_referral(status: "submitted", case_status: "closed")
    assert_equal [ :could_not_determine, :not_in_review ], answer_of(confirm(authorization_number: AUTH))
  end

  test "a denied referral on a closed case is not a determined no" do
    make_referral(status: "denied", auth: nil, case_status: "closed")
    result = confirm(patient_name: PATIENT_NAME, date_of_birth: DOB)
    assert_equal [ :could_not_determine, :not_in_review ], answer_of(result)
  end

  test "patient path: an authorized referral on a closed case does not make an in-review one covered" do
    make_referral(case_status: "closed")
    pending = make_referral(status: "submitted", auth: nil)
    result = confirm(patient_name: PATIENT_NAME, date_of_birth: DOB)
    assert_equal [ :pending, :in_review ], answer_of(result)
    assert_equal pending.id, last_audit.prc_referral_id
  end

  test "patient path: a denied referral on a closed case does not contradict an active authorization" do
    make_referral(status: "denied", auth: nil, case_status: "closed")
    make_referral
    result = confirm(patient_name: PATIENT_NAME, date_of_birth: DOB)
    assert_equal [ :covered, :authorized ], answer_of(result)
    assert_equal AUTH, result.authorization_number
  end

  test "a referral whose case was closed after authorization stops answering covered" do
    referral = make_referral
    assert_equal [ :covered, :authorized ], answer_of(confirm(authorization_number: AUTH))
    referral.case.update_columns(status: "closed")
    assert_equal [ :could_not_determine, :not_in_review ], answer_of(confirm(authorization_number: AUTH))
  end

  # -- 6. a referral in this tenant on a case in another tenant -----------------

  def referral_on_foreign_case(status: "authorized")
    referral = make_referral(status: status)
    foreign_case = make_case(tenant: OTHER_TENANT)
    referral.update_columns(case_id: foreign_case.id)
    referral
  end

  test "authorization path: a referral hung off another tenant's case does not contribute" do
    referral_on_foreign_case
    result = confirm(authorization_number: AUTH)
    assert_equal [ :could_not_determine, :no_record ], answer_of(result)
    assert_nil last_audit.prc_referral_id
  end

  test "authorization path: same with an ambient tenant set to this tenant" do
    referral_on_foreign_case
    result = with_tenant(TENANT) { confirm(authorization_number: AUTH) }
    assert_equal [ :could_not_determine, :no_record ], answer_of(result)
  end

  test "patient path: a referral hung off another tenant's case does not contribute" do
    referral_on_foreign_case
    result = confirm(patient_name: PATIENT_NAME, date_of_birth: DOB)
    assert_equal [ :could_not_determine, :no_record ], answer_of(result)
  end

  test "patient path: a foreign-case denial does not contradict this tenant's authorization" do
    referral_on_foreign_case(status: "denied")
    make_referral(auth: "AUTH-963-0002")
    result = confirm(patient_name: PATIENT_NAME, date_of_birth: DOB)
    assert_equal [ :covered, :authorized ], answer_of(result)
    assert_equal "AUTH-963-0002", result.authorization_number
  end
end
