# frozen_string_literal: true

require "test_helper"

# corvid#963: further fail-closed cases for CoverageConfirmationService,
# beyond the spec in coverage_confirmation_service_test.rb.
class Corvid::CoverageConfirmationServiceEdgeTest < ActiveSupport::TestCase
  TENANT = "tnt_963"
  FACILITY = "fac_963"
  AUTH = "AUTH-963-0001"
  SERVICE_DATE = Date.new(2026, 7, 15)

  class NilAdapter
    def search_patients(_query) = nil
  end

  setup do
    @adapter = Corvid::Adapters::MockAdapter.new
  end

  def make_referral(facility: FACILITY, line_facility: FACILITY)
    Corvid::TenantContext.with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pat_963_a", facility_identifier: facility)
      referral = Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: facility, status: "authorized", authorization_number: AUTH
      )
      Corvid::PrcReferralServiceLine.create!(
        prc_referral: referral, facility_identifier: line_facility, service_code: "SVC963",
        service_from: Date.new(2026, 7, 1), service_through: Date.new(2026, 7, 31)
      )
      referral
    end
  end

  def confirm(adapter: @adapter, facility: nil, **overrides)
    Corvid::CoverageConfirmationService.new(tenant: TENANT, adapter: adapter, facility: facility).confirm(
      requested_by: "usr_963_clerk", requesting_organization: "org_963_facility",
      service_code: "SVC963", service_date: SERVICE_DATE, **overrides
    )
  end

  test "a DateTime service date is not a Date and answers incomplete_request" do
    make_referral
    result = confirm(authorization_number: AUTH, service_date: SERVICE_DATE.to_datetime)
    assert_equal [ :could_not_determine, :incomplete_request ], [ result.answer, result.reason ]
  end

  test "a non-String authorization number answers incomplete_request" do
    make_referral
    result = confirm(authorization_number: 963_0001)
    assert_equal [ :could_not_determine, :incomplete_request ], [ result.answer, result.reason ]
    assert_equal "authorization_number", Corvid::CoverageConfirmation.unscoped.last.lookup_method
  end

  test "an adapter that returns nil answers lookup_failed" do
    make_referral
    result = confirm(adapter: NilAdapter.new, patient_name: "Testy Quill", date_of_birth: Date.new(1980, 3, 14))
    assert_equal [ :could_not_determine, :lookup_failed ], [ result.answer, result.reason ]
  end

  test "a matched patient without an identifier answers lookup_failed" do
    @adapter.add_patient("", display_name: "Testy Quill", dob: Date.new(1980, 3, 14))
    make_referral
    result = confirm(patient_name: "Testy Quill", date_of_birth: Date.new(1980, 3, 14))
    assert_equal [ :could_not_determine, :lookup_failed ], [ result.answer, result.reason ]
  end

  test "an impossible ISO adapter dob is not a match" do
    @adapter.add_patient("pat_963_a", display_name: "Testy Quill", dob: "1980-02-30")
    make_referral
    result = confirm(patient_name: "Testy Quill", date_of_birth: Date.new(1980, 3, 1))
    assert_equal [ :could_not_determine, :no_record ], [ result.answer, result.reason ]
  end

  test "with a facility, a service line recorded for another facility does not contribute" do
    make_referral(facility: FACILITY, line_facility: "fac_963_b")
    result = confirm(facility: FACILITY, authorization_number: AUTH)
    assert_equal [ :could_not_determine, :no_matching_service ], [ result.answer, result.reason ]
  end

  test "requested_by is stored stripped" do
    make_referral
    confirm(authorization_number: AUTH, requested_by: "  usr_963_clerk ")
    assert_equal "usr_963_clerk", Corvid::CoverageConfirmation.unscoped.last.requested_by_identifier
  end

  test "a non-String requested_by raises ArgumentError and writes nothing" do
    assert_raises(ArgumentError) { confirm(authorization_number: AUTH, requested_by: :usr_963_clerk) }
    assert_equal 0, Corvid::CoverageConfirmation.unscoped.count
  end
end
