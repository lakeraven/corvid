# frozen_string_literal: true

# FK-correct table cleanup shared by minitest (test/test_helper.rb) and
# cucumber (features/support/env.rb), so both suites delete the same tables
# in the same order. Order matters due to foreign keys: children before
# parents (see add_foreign_key in test/dummy/db/schema.rb).
def clean_corvid_tables!
  Corvid::FmapDetermination.unscoped.delete_all
  Corvid::FacilityAuthority.unscoped.delete_all
  Corvid::FmapRule.unscoped.delete_all
  Corvid::FeeSchedule.unscoped.delete_all
  Corvid::FeeScheduleEntry.unscoped.delete_all
  Corvid::IppsDrgWeight.unscoped.delete_all
  Corvid::IppsHospitalRate.unscoped.delete_all
  Corvid::OppsApcWeight.unscoped.delete_all
  Corvid::OppsConversionFactor.unscoped.delete_all
  Corvid::ZipLocality.unscoped.delete_all
  if Corvid.const_defined?(:ZipCbsaCrosswalk, false)
    Corvid::ZipCbsaCrosswalk.unscoped.delete_all
  end
  Corvid::LocalityLookup.clear_cache!
  Corvid::ApiCallLog.unscoped.delete_all
  Corvid::ApiCallRollup.unscoped.delete_all if Corvid.const_defined?(:ApiCallRollup, false)
  Corvid::ApiCallRollupPeriod.unscoped.delete_all if Corvid.const_defined?(:ApiCallRollupPeriod, false)
  Corvid::Payment.unscoped.delete_all
  Corvid::ClaimSubmission.unscoped.delete_all
  Corvid::BillingTransaction.unscoped.delete_all
  Corvid::EligibilityChecklist.unscoped.delete_all
  Corvid::Determination.unscoped.delete_all
  Corvid::PrcEligibilityDecision.unscoped.delete_all
  Corvid::AlternateResourceCheck.unscoped.delete_all
  Corvid::CommitteeReview.unscoped.delete_all
  Corvid::PrcOverpaymentAnalysis.unscoped.delete_all
  Corvid::PrcPayment.unscoped.delete_all
  Corvid::PrcObligation.unscoped.delete_all
  Corvid::Task.unscoped.delete_all
  # Before referrals: the fulfilment trail's foreign key restricts, so a report
  # left behind by an interrupted run would fail the next setup on the FK
  # rather than being cleaned up.
  Corvid::ReferralFulfilmentReport.unscoped.delete_all
  Corvid::ReferralContactAttempt.unscoped.delete_all
  Corvid::AfterHoursIntake.unscoped.delete_all
  Corvid::ReferralFollowUpRequest.unscoped.delete_all
  Corvid::ReferralFollowUp.unscoped.delete_all
  Corvid::MedicaidRenewal.unscoped.delete_all
  Corvid::Resource.unscoped.delete_all
  Corvid::ProviderCredential.unscoped.delete_all
  if Corvid.const_defined?(:IsdeaaCostEntry, false)
    Corvid::IsdeaaCostEntry.unscoped.delete_all
  end
  if Corvid.const_defined?(:ReferralStatusSync, false)
    Corvid::ReferralStatusSync.unscoped.delete_all
  end
  if Corvid.const_defined?(:CommunityReferralTransition, false)
    Corvid::CommunityReferralTransition.unscoped.delete_all
  end
  if Corvid.const_defined?(:CommunityReferral, false)
    Corvid::CommunityReferral.unscoped.delete_all
  end
  if Corvid.const_defined?(:PatientNotification, false)
    Corvid::PatientNotification.unscoped.delete_all
  end
  Corvid::PrcReferral.unscoped.delete_all
  # Before case programs and cases: outcomes reference corvid_cases (corvid#332).
  if Corvid.const_defined?(:CaseOutcome, false)
    Corvid::CaseOutcome.unscoped.delete_all
  end
  Corvid::CaseProgram.unscoped.delete_all
  Corvid::Case.unscoped.delete_all
  Corvid::CareTeamMember.unscoped.delete_all
  Corvid::CareTeam.unscoped.delete_all
  # No foreign keys. Deleted with the other tenant tables so a row left by
  # one example is not visible to the next.
  Corvid::NetworkProvider.unscoped.delete_all
  truncate_compensation_plans!
end

# Effective compensation plans refuse DELETE (row triggers). TRUNCATE is
# not blocked, so components and plans are cleared together when any row
# remains.
def truncate_compensation_plans!
  return unless ActiveRecord::Base.connection.data_source_exists?("corvid_compensation_plans")

  plans = Corvid::CompensationPlan.unscoped
  components = Corvid::CompensationPlanComponent.unscoped
  return unless plans.exists? || components.exists?

  ActiveRecord::Base.connection.execute(
    "TRUNCATE corvid_compensation_plan_components, corvid_compensation_plans"
  )
end
