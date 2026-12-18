# frozen_string_literal: true

require "test_helper"

# corvid#963, review threads on PR #1111:
# - the patient search asks the adapter for the squished name, so a patient
#   whose stored name only normalises to the same name is never seen, and a
#   single visible match answers :covered when the match is ambiguous;
# - the Case lookup omits the facility restriction applied to referrals and
#   service lines.
class Corvid::CoverageConfirmationReviewThreadsTest < ActiveSupport::TestCase
  TENANT = "tnt_963"
  SERVICE = "SVC963"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)
  SERVICE_DATE = Date.new(2026, 7, 15)
  AUTH = "AUTH-963-0001"
  PATIENT_A = "pat_963_a"
  PATIENT_B = "pat_963_b"
  PATIENT_NAME = "Testy Quill"
  DOB = Date.new(1980, 3, 14)
  FACILITY_A = "fac_963_a"
  FACILITY_B = "fac_963_b"

  setup do
    @adapter = Corvid::Adapters::MockAdapter.new
  end

  def make_referral(patient: PATIENT_A, case_facility: FACILITY_A, facility: FACILITY_A)
    Corvid::TenantContext.with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: patient, facility_identifier: case_facility, status: "active")
      referral = Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: facility, status: "authorized", authorization_number: AUTH
      )
      Corvid::PrcReferralServiceLine.create!(
        prc_referral: referral, facility_identifier: facility, service_code: SERVICE,
        service_from: FROM, service_through: THROUGH
      )
      referral
    end
  end

  def confirm(facility: nil, **overrides)
    Corvid::CoverageConfirmationService.new(tenant: TENANT, adapter: @adapter, facility: facility).confirm(
      **{ requested_by: "usr_963_clerk", requesting_organization: "org_963_facility",
          service_code: SERVICE, service_date: SERVICE_DATE }.merge(overrides)
    )
  end

  def answer_of(result) = [ result.answer, result.reason ]

  def audit_count = Corvid::CoverageConfirmation.unscoped.count

  def last_audit = Corvid::CoverageConfirmation.unscoped.order(:id).last

  # -- 2. two patients whose names normalise equal ---------------------------------

  # Second patient's stored display name => the name the caller sends.
  NORMALISING_EQUAL = {
    "two inner spaces, caller sends single-spaced" => [ "Testy  Quill", "Testy Quill" ],
    "two inner spaces, caller sends double-spaced" => [ "Testy  Quill", "Testy  Quill" ],
    "a tab between the names" => [ "Testy\tQuill", "Testy Quill" ],
    "a leading space" => [ " Testy Quill", "Testy Quill" ],
    "a trailing space" => [ "Testy Quill ", "Testy Quill" ],
    "a case variant" => [ "testy quill", "Testy Quill" ],
    "a case variant with two inner spaces" => [ "TESTY  QUILL", "testy quill" ]
  }.freeze

  NORMALISING_EQUAL.each do |label, (stored_b, requested)|
    test "patient path: a second patient with #{label} makes the match ambiguous, not covered" do
      @adapter.add_patient(PATIENT_A, display_name: PATIENT_NAME, dob: DOB)
      @adapter.add_patient(PATIENT_B, display_name: stored_b, dob: DOB)
      make_referral(patient: PATIENT_A)

      result = confirm(patient_name: requested, date_of_birth: DOB)

      assert_equal [ :could_not_determine, :ambiguous_match ], answer_of(result),
        "stored #{stored_b.inspect}, requested #{requested.inspect}"
      assert_nil result.authorization_number
      assert_equal 1, audit_count
      assert_equal "ambiguous_match", last_audit.reason
    end
  end

  test "guard: a single exact patient on the patient path still answers covered" do
    @adapter.add_patient(PATIENT_A, display_name: PATIENT_NAME, dob: DOB)
    make_referral(patient: PATIENT_A)

    result = confirm(patient_name: PATIENT_NAME, date_of_birth: DOB)

    assert_equal [ :covered, :authorized ], answer_of(result)
    assert_equal AUTH, result.authorization_number
    assert_equal 1, audit_count
  end

  # -- 3. the Case lookup honours the service's facility -----------------------------

  test "authorization path: a Case tagged for another facility does not answer covered" do
    make_referral(case_facility: FACILITY_B)

    result = confirm(facility: FACILITY_A, authorization_number: AUTH)

    assert_equal :could_not_determine, result.answer, "got #{answer_of(result).inspect}"
    assert_nil result.authorization_number
    assert_equal :no_record, result.reason
    assert_equal 1, audit_count
  end

  test "patient path: a Case tagged for another facility does not answer covered" do
    @adapter.add_patient(PATIENT_A, display_name: PATIENT_NAME, dob: DOB)
    make_referral(case_facility: FACILITY_B)

    result = confirm(facility: FACILITY_A, patient_name: PATIENT_NAME, date_of_birth: DOB)

    assert_equal :could_not_determine, result.answer, "got #{answer_of(result).inspect}"
    assert_nil result.authorization_number
    assert_equal :no_record, result.reason
    assert_equal 1, audit_count
  end

  test "guard: a Case tagged for the service's facility answers covered on both paths" do
    @adapter.add_patient(PATIENT_A, display_name: PATIENT_NAME, dob: DOB)
    make_referral(case_facility: FACILITY_A)

    assert_equal [ :covered, :authorized ], answer_of(confirm(facility: FACILITY_A, authorization_number: AUTH))
    assert_equal [ :covered, :authorized ],
      answer_of(confirm(facility: FACILITY_A, patient_name: PATIENT_NAME, date_of_birth: DOB))
  end

  test "guard: a service with no facility answers covered when the Case is tagged for another facility" do
    @adapter.add_patient(PATIENT_A, display_name: PATIENT_NAME, dob: DOB)
    make_referral(case_facility: FACILITY_B)

    assert_equal [ :covered, :authorized ], answer_of(confirm(authorization_number: AUTH))
    assert_equal [ :covered, :authorized ],
      answer_of(confirm(patient_name: PATIENT_NAME, date_of_birth: DOB))
  end
end
