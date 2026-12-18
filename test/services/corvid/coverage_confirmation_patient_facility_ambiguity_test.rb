# frozen_string_literal: true

require "test_helper"

# corvid#963, owner ruling: on the patient path, one patient with referrals
# at two facilities for the same service and date must not answer :covered
# when the service is scoped to one facility while the tenant-wide lookup
# answers :ambiguous_match or :contradictory. Whenever the unscoped lookup
# for that patient is ambiguous or contradictory, the facility-scoped
# confirmation answers :could_not_determine with the same reason (sent for
# review). The facility filter may narrow candidates, but it never turns
# ambiguity or contradiction into :covered.
class Corvid::CoverageConfirmationPatientFacilityAmbiguityTest < ActiveSupport::TestCase
  TENANT = "tnt_963pf"
  OTHER_TENANT = "tnt_963pf_other"
  SERVICE = "SVC963PF"
  OTHER_SERVICE = "SVC963PFX"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)
  SERVICE_DATE = Date.new(2026, 7, 15)
  AUTH_X = "AUTH-963PF-000X"
  AUTH_Y = "AUTH-963PF-000Y"
  PATIENT_A = "pat_963pf_a"
  PATIENT_NAME = "Testy Quill"
  DOB = Date.new(1980, 3, 14)
  FACILITY_A = "fac_963pf_a"
  FACILITY_B = "fac_963pf_b"

  setup do
    @adapter = Corvid::Adapters::MockAdapter.new
    @adapter.add_patient(PATIENT_A, display_name: PATIENT_NAME, dob: DOB)
  end

  # One referral with one service line for PATIENT_A. `facility` tags the
  # referral, its Case and its service line.
  def make_referral(tenant: TENANT, facility: FACILITY_A, status: "authorized", authorization_number: AUTH_X,
                    service_code: SERVICE, case_status: "active")
    Corvid::TenantContext.with_tenant(tenant) do
      kase = Corvid::Case.create!(patient_identifier: PATIENT_A, facility_identifier: facility, status: case_status)
      referral = Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963pf_#{SecureRandom.hex(4)}",
        facility_identifier: facility, status: status, authorization_number: authorization_number
      )
      Corvid::PrcReferralServiceLine.create!(
        prc_referral: referral, facility_identifier: facility, service_code: service_code,
        service_from: FROM, service_through: THROUGH
      )
      referral
    end
  end

  def confirm(facility: nil)
    Corvid::CoverageConfirmationService.new(tenant: TENANT, adapter: @adapter, facility: facility).confirm(
      requested_by: "usr_963pf_clerk", requesting_organization: "org_963pf_facility",
      service_code: SERVICE, service_date: SERVICE_DATE, patient_name: PATIENT_NAME, date_of_birth: DOB
    )
  end

  def answer_of(result) = [ result.answer, result.reason ]

  def audits = Corvid::CoverageConfirmation.unscoped.order(:id).to_a

  def assert_sent_for_review(result, reason)
    assert_equal [ :could_not_determine, reason ], answer_of(result)
    assert_nil result.authorization_number
    rows = audits
    assert_equal 1, rows.size, "expected exactly one audit row"
    assert_equal "could_not_determine", rows.first.answer
    assert_equal reason.to_s, rows.first.reason
    assert_nil rows.first.prc_referral_id
  end

  def assert_covered_with_x(result)
    assert_equal [ :covered, :authorized ], answer_of(result)
    assert_equal AUTH_X, result.authorization_number
    rows = audits
    assert_equal 1, rows.size, "expected exactly one audit row"
    assert_equal "covered", rows.first.answer
    assert_equal "authorized", rows.first.reason
  end

  # -- contradictory ---------------------------------------------------------------

  test "contradictory: authorized at A and denied at B answers contradictory with no facility" do
    make_referral
    make_referral(facility: FACILITY_B, status: "denied", authorization_number: nil)

    assert_sent_for_review confirm, :contradictory
  end

  test "contradictory: authorized at A and denied at B stays contradictory when scoped to A" do
    make_referral
    make_referral(facility: FACILITY_B, status: "denied", authorization_number: nil)

    assert_sent_for_review confirm(facility: FACILITY_A), :contradictory
  end

  # -- ambiguous -------------------------------------------------------------------

  test "ambiguous: authorized at A and B with different numbers answers ambiguous_match with no facility" do
    make_referral
    make_referral(facility: FACILITY_B, authorization_number: AUTH_Y)

    assert_sent_for_review confirm, :ambiguous_match
  end

  test "ambiguous: authorized at A and B with different numbers stays ambiguous when scoped to A" do
    make_referral
    make_referral(facility: FACILITY_B, authorization_number: AUTH_Y)

    assert_sent_for_review confirm(facility: FACILITY_A), :ambiguous_match
  end

  test "ambiguous: authorized at A and B with different numbers stays ambiguous when scoped to B" do
    make_referral
    make_referral(facility: FACILITY_B, authorization_number: AUTH_Y)

    assert_sent_for_review confirm(facility: FACILITY_B), :ambiguous_match
  end

  # -- guards ----------------------------------------------------------------------

  test "guard: authorized at A only, scoped to A, answers covered" do
    make_referral

    assert_covered_with_x confirm(facility: FACILITY_A)
  end

  test "guard: authorized at A and in review at B, scoped to A, answers covered" do
    make_referral
    make_referral(facility: FACILITY_B, status: "submitted", authorization_number: nil)

    assert_covered_with_x confirm(facility: FACILITY_A)
  end

  test "guard: authorized at A and in review at B answers covered with no facility" do
    make_referral
    make_referral(facility: FACILITY_B, status: "submitted", authorization_number: nil)

    assert_covered_with_x confirm
  end

  test "guard: a denied referral at B in another tenant does not affect the scoped answer" do
    make_referral
    make_referral(tenant: OTHER_TENANT, facility: FACILITY_B, status: "denied", authorization_number: nil)

    assert_covered_with_x confirm(facility: FACILITY_A)
  end

  test "guard: a denied referral at B on a closed Case does not make the scoped answer contradictory" do
    make_referral
    make_referral(facility: FACILITY_B, status: "denied", authorization_number: nil, case_status: "closed")

    assert_covered_with_x confirm(facility: FACILITY_A)
  end

  test "guard: a denied referral at B for a different service code does not affect the scoped answer" do
    make_referral
    make_referral(facility: FACILITY_B, status: "denied", authorization_number: nil, service_code: OTHER_SERVICE)

    assert_covered_with_x confirm(facility: FACILITY_A)
  end
end
