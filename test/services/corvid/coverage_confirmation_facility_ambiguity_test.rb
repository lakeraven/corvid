# frozen_string_literal: true

require "test_helper"

# corvid#963, owner ruling on PR #1111: fail closed. When a lookup is
# ambiguous because the data is inconsistent (two referrals in one tenant
# share an authorization number, or two patients share a name and date of
# birth), the answer stays :could_not_determine with reason :ambiguous_match
# (sent for review), even when the service's facility filter would narrow it
# to one candidate. The facility filter may narrow candidates, but it never
# turns ambiguity into a coverage answer.
class Corvid::CoverageConfirmationFacilityAmbiguityTest < ActiveSupport::TestCase
  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"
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

  # One referral with one service line. `facility` tags the referral,
  # `case_facility` its Case, `line_facility` its service line.
  def make_referral(tenant: TENANT, patient: PATIENT_A, facility: FACILITY_A, case_facility: facility,
                    line_facility: facility, status: "authorized", authorization_number: AUTH)
    Corvid::TenantContext.with_tenant(tenant) do
      kase = Corvid::Case.create!(patient_identifier: patient, facility_identifier: case_facility, status: "active")
      referral = Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: facility, status: status, authorization_number: authorization_number
      )
      Corvid::PrcReferralServiceLine.create!(
        prc_referral: referral, facility_identifier: line_facility, service_code: SERVICE,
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

  def audits = Corvid::CoverageConfirmation.unscoped.order(:id).to_a

  def assert_sent_for_review(result)
    assert_equal [ :could_not_determine, :ambiguous_match ], answer_of(result)
    assert_nil result.authorization_number
    rows = audits
    assert_equal 1, rows.size, "expected exactly one audit row"
    assert_equal "could_not_determine", rows.first.answer
    assert_equal "ambiguous_match", rows.first.reason
    assert_nil rows.first.prc_referral_id
  end

  # -- authorization path ----------------------------------------------------------

  test "authorization path: a second referral with the same number on another facility's Case stays ambiguous" do
    make_referral
    make_referral(case_facility: FACILITY_B)

    assert_sent_for_review confirm(facility: FACILITY_A, authorization_number: AUTH)
  end

  test "authorization path: a second referral with the same number entirely at another facility stays ambiguous" do
    make_referral
    make_referral(facility: FACILITY_B)

    assert_sent_for_review confirm(facility: FACILITY_A, authorization_number: AUTH)
  end

  test "authorization path: a denied second referral at another facility does not resolve the ambiguity" do
    make_referral
    make_referral(facility: FACILITY_B, status: "denied")

    assert_sent_for_review confirm(facility: FACILITY_A, authorization_number: AUTH)
  end

  # -- patient path ----------------------------------------------------------------

  test "patient path: a same-name same-birthdate patient with a referral at another facility stays ambiguous" do
    @adapter.add_patient(PATIENT_A, display_name: PATIENT_NAME, dob: DOB)
    @adapter.add_patient(PATIENT_B, display_name: PATIENT_NAME, dob: DOB)
    make_referral(patient: PATIENT_A)
    make_referral(patient: PATIENT_B, facility: FACILITY_B)

    assert_sent_for_review confirm(facility: FACILITY_A, patient_name: PATIENT_NAME, date_of_birth: DOB)
  end

  # -- guards ----------------------------------------------------------------------

  test "guard: the same authorization number in another tenant does not make the lookup ambiguous" do
    make_referral
    make_referral(tenant: OTHER_TENANT)

    result = confirm(facility: FACILITY_A, authorization_number: AUTH)

    assert_equal [ :covered, :authorized ], answer_of(result)
    assert_equal AUTH, result.authorization_number
    assert_equal 1, audits.size
  end

  test "guard: a single referral entirely at another facility answers no_record, never covered" do
    make_referral(facility: FACILITY_B)

    result = confirm(facility: FACILITY_A, authorization_number: AUTH)

    assert_equal [ :could_not_determine, :no_record ], answer_of(result)
    assert_nil result.authorization_number
    rows = audits
    assert_equal 1, rows.size
    assert_equal "could_not_determine", rows.first.answer
    assert_equal "no_record", rows.first.reason
    assert_nil rows.first.prc_referral_id
  end

  test "guard: a service with no facility answers ambiguous_match for two referrals sharing a number" do
    make_referral
    make_referral(facility: FACILITY_B)

    assert_sent_for_review confirm(authorization_number: AUTH)
  end
end
