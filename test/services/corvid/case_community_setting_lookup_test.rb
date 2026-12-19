# frozen_string_literal: true

require "test_helper"

# Issue #902 (review round 2): payment-adjacent services look up a Case by
# patient and facility. With no facility in context that lookup is
# facility_identifier: nil, which a community-setting Case also matches
# (community Cases have no facility). A prior authorization or referral
# submitted without a facility must never attach to a community-setting Case:
# it attaches to a non-community Case (care_setting NULL or "facility"),
# creating one if needed.
class Corvid::CaseCommunitySettingLookupTest < ActiveSupport::TestCase
  TENANT = "tnt_cs"

  def community_case_for(patient)
    Corvid::Case.create!(patient_identifier: patient, care_setting: "community",
                         community_identifier: "cmty_alpha")
  end

  def build_fhir_claim(patient_reference)
    {
      resourceType: "Claim",
      status: "active",
      use: "preauthorization",
      patient: { reference: patient_reference },
      provider: { reference: "Practitioner/pr-cs-001" },
      total: { value: 2500, currency: "USD" },
      item: [ { productOrService: "MRI" } ]
    }
  end

  def assert_attached_outside_community(referral, community_case)
    kase = referral.case
    refute_equal community_case.id, kase.id,
                 "the referral attached to the community-setting Case"
    refute_equal "community", kase.care_setting
    assert_nil kase.community_identifier
    assert_equal "community", community_case.reload.care_setting
    assert_empty community_case.prc_referrals.reload.to_a,
                 "the community-setting Case gained a referral"
  end

  # -- PriorAuthorizationApiService.submit_from_claim -------------------------

  test "submit_from_claim with no facility never attaches to the patient's community-setting Case" do
    with_tenant(TENANT) do
      Corvid::TenantContext.current_facility_identifier = nil
      community = community_case_for("pt-cs-601")

      Corvid::PriorAuthorizationApiService.submit_from_claim(build_fhir_claim("Patient/pt-cs-601"))

      referral = Corvid::PrcReferral.order(created_at: :desc).first
      assert_equal "pt-cs-601", referral.case.patient_identifier
      assert_attached_outside_community(referral, community)
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "submit_from_claim with no facility reuses an existing legacy Case, not the community one" do
    with_tenant(TENANT) do
      Corvid::TenantContext.current_facility_identifier = nil
      community = community_case_for("pt-cs-602")
      legacy = Corvid::Case.create!(patient_identifier: "pt-cs-602")

      Corvid::PriorAuthorizationApiService.submit_from_claim(build_fhir_claim("Patient/pt-cs-602"))

      referral = Corvid::PrcReferral.order(created_at: :desc).first
      assert_equal legacy.id, referral.case.id
      assert_attached_outside_community(referral, community)
    ensure
      Corvid::TenantContext.reset!
    end
  end

  # -- AuthorizationWizard#submit! --------------------------------------------

  def filled_wizard(patient)
    wizard = Corvid::AuthorizationWizard.new(patient_identifier: patient)
    wizard.data.merge!(
      service_requested: "Cardiology Consultation",
      reason_for_referral: "TEST REASON",
      medical_priority: 3,
      estimated_cost: 5_000
    )
    wizard
  end

  test "wizard submit! with no facility never attaches to the patient's community-setting Case" do
    with_tenant(TENANT) do
      Corvid::TenantContext.current_facility_identifier = nil
      community = community_case_for("pt_cs_603")
      wizard = filled_wizard("pt_cs_603")
      assert_nil wizard.facility_identifier

      result = wizard.submit!

      assert result[:success], result[:errors].inspect
      assert_equal "pt_cs_603", result[:referral].case.patient_identifier
      assert_attached_outside_community(result[:referral], community)
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "wizard submit! with no facility reuses an existing legacy Case, not the community one" do
    with_tenant(TENANT) do
      Corvid::TenantContext.current_facility_identifier = nil
      community = community_case_for("pt_cs_604")
      legacy = Corvid::Case.create!(patient_identifier: "pt_cs_604")

      result = filled_wizard("pt_cs_604").submit!

      assert result[:success], result[:errors].inspect
      assert_equal legacy.id, result[:referral].case.id
      assert_attached_outside_community(result[:referral], community)
    ensure
      Corvid::TenantContext.reset!
    end
  end

  # -- ProgramCaseAuditService.program_compliance_summary (round 4) -------------

  # A numeric facility identifier must still count the Case stored at that
  # facility. Reporting zero would read as "determined none" for a facility
  # that has a program Case.
  test "program_compliance_summary with an Integer facility identifier counts the Case at that facility" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_cs_701", facility_identifier: "42")
      Corvid::CaseProgram.create!(case: kase, program_code: "tb", enrollment_date: Date.current)
      other = Corvid::Case.create!(patient_identifier: "pt_cs_702", facility_identifier: "43")
      Corvid::CaseProgram.create!(case: other, program_code: "tb", enrollment_date: Date.current)

      summary = Corvid::ProgramCaseAuditService.program_compliance_summary(
        program_type: "tb", facility_identifier: 42
      )

      assert_equal 1, summary[:total_cases]
      assert_equal 1, summary[:open_cases]
    end
  end
end
