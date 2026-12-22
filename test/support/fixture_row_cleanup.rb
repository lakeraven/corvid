# frozen_string_literal: true

# Teardown cleanup for non-transactional tests that commit real rows.
#
# Each test file keeps its own ids and a one-line private wrapper passes them in
# and resets them. Tables only some tests touch are opt-in keywords, so a caller
# deletes exactly the rows it deleted before.
module FixtureRowCleanup
  private

  # Deletes claims, then syncs, by id; then the referrals' child rows, the
  # referrals, and their cases plus `case_ids`. With no referral ids, only
  # `case_ids` are deleted.
  def delete_created_fixture_rows(referral_ids:, claim_ids: nil, sync_ids: nil, case_ids: [],
                                  determinations: false, patient_notifications: false)
    Corvid::ClaimSubmission.unscoped.where(id: claim_ids).delete_all if claim_ids.present?
    Corvid::ReferralStatusSync.unscoped.where(id: sync_ids).delete_all if sync_ids.present?

    if referral_ids.blank?
      Corvid::Case.unscoped.where(id: case_ids).delete_all if case_ids.present?
      return
    end

    if determinations
      Corvid::Determination.unscoped.where(
        determinable_type: "Corvid::PrcReferral",
        determinable_id: referral_ids
      ).delete_all
    end
    Corvid::CommitteeReview.unscoped.where(prc_referral_id: referral_ids).delete_all
    Corvid::AlternateResourceCheck.unscoped.where(prc_referral_id: referral_ids).delete_all
    Corvid::EligibilityChecklist.unscoped.where(prc_referral_id: referral_ids).delete_all
    referral_case_ids = Corvid::PrcReferral.unscoped.where(id: referral_ids).pluck(:case_id)
    Corvid::ReferralStatusSync.unscoped.where(prc_referral_id: referral_ids).delete_all
    Corvid::PatientNotification.unscoped.where(prc_referral_id: referral_ids).delete_all if patient_notifications
    Corvid::PrcReferral.unscoped.where(id: referral_ids).delete_all
    Corvid::Case.unscoped.where(id: (referral_case_ids + case_ids).uniq).delete_all
  end

  def cleanup_zip_cbsa_crosswalk_rows!
    return unless Corvid.const_defined?(:ZipCbsaCrosswalk, false)

    Corvid::ZipCbsaCrosswalk.unscoped.delete_all
  end
end
