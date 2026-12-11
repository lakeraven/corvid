# frozen_string_literal: true

require "test_helper"

# corvid#118: social care referrals must stay outside the PRC authorization path.
class Corvid::SocialCareReferralSeparationTest < ActiveSupport::TestCase
  TENANT = "tnt_118"
  FACILITY = "fac_118"
  PATIENT = "pt_118_sep"

  PRC_INSTANCE_METHODS = %i[
    authorize! deny! defer! estimated_cost priority case
    eligibility_checklist alternate_resource_checks committee_reviews
  ].freeze

  test "SocialCareReferral is not a subclass of PrcReferral" do
    refute Corvid::SocialCareReferral <= Corvid::PrcReferral
  end

  test "SocialCareReferral table differs from PrcReferral" do
    social = Corvid::SocialCareReferral.column_names
    prc = Corvid::PrcReferral.column_names
    refute_equal social.sort, prc.sort
    assert_includes social, "patient_identifier"
    refute_includes social, "case_id"
    assert_includes prc, "case_id"
    refute_includes prc, "need_category"
  end

  test "SocialCareReferral does not include Determinable or CurrencyImmutable" do
    refute Corvid::SocialCareReferral.include?(Corvid::Determinable)
    refute Corvid::SocialCareReferral.include?(Corvid::CurrencyImmutable)
  end

  test "instances do not respond to PRC authorization or budgeting APIs" do
    with_tenant(TENANT) do
      referral = Corvid::SocialCareReferral.create!(
        facility_identifier: FACILITY, patient_identifier: PATIENT
      )
      PRC_INSTANCE_METHODS.each do |method|
        refute_respond_to referral, method
      end
    end
  end

  test "creating social care referrals does not change PrcReferral or Case counts" do
    with_tenant(TENANT) do
      prc_before = Corvid::PrcReferral.count
      case_before = Corvid::Case.count

      Corvid::SocialCareReferral.create!(
        facility_identifier: FACILITY, patient_identifier: "pt_118_sep_a"
      )
      Corvid::SocialCareReferral.create!(
        facility_identifier: FACILITY, patient_identifier: "pt_118_sep_b"
      )

      assert_equal prc_before, Corvid::PrcReferral.count
      assert_equal case_before, Corvid::Case.count
    end
  end

  test "PrcReferral.for_patient_identifier does not return social care referrals" do
    with_tenant(TENANT) do
      Corvid::SocialCareReferral.create!(facility_identifier: FACILITY, patient_identifier: PATIENT)

      kase = Corvid::Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
      prc = Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "rf_118_sep", facility_identifier: FACILITY
      )

      results = Corvid::PrcReferral.for_patient_identifier(PATIENT).to_a
      assert_equal [ prc.id ], results.map(&:id)
      refute results.any? { |r| r.is_a?(Corvid::SocialCareReferral) }
    end
  end
end
