# frozen_string_literal: true

require "test_helper"

# corvid#118: PRC determinations must not attach to social care referrals.
class Corvid::DeterminationDeterminableGuardTest < ActiveSupport::TestCase
  TENANT = "tnt_118"
  FACILITY = "fac_118"

  def build_prc_referral(suffix)
    kase = Corvid::Case.create!(patient_identifier: "pt_118_prc_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(
      case: kase, referral_identifier: "rf_118_#{suffix}", facility_identifier: FACILITY
    )
  end

  def build_social_care_referral(suffix)
    Corvid::SocialCareReferral.create!(
      facility_identifier: FACILITY, patient_identifier: "pt_118_scr_#{suffix}"
    )
  end

  test "determination cannot attach to a social care referral" do
    with_tenant(TENANT) do
      social = build_social_care_referral("a")
      det = Corvid::Determination.new(
        determinable: social, decision_method: "automated", outcome: "approved"
      )
      refute det.valid?
      assert det.errors[:determinable].any?
      refute det.save
    end
  end

  test "determination still saves for Case and PrcReferral determinables" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_118_case", facility_identifier: FACILITY)
      case_det = Corvid::Determination.new(
        determinable: kase, decision_method: "automated", outcome: "approved"
      )
      assert case_det.valid?
      assert case_det.save

      prc = build_prc_referral("b")
      prc_det = Corvid::Determination.new(
        determinable: prc, decision_method: "automated", outcome: "approved"
      )
      assert prc_det.valid?
      assert prc_det.save
    end
  end
end
