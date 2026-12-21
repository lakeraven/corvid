# frozen_string_literal: true

ENV["RAILS_ENV"] = "test"

require_relative "dummy/config/environment"
require "rails/test_help"
require "active_job"
require "active_job/test_helper"
require_relative "../features/support/alternate_resource_exhaustion_helper"

# FK-correct table cleanup. Mirrors features/support/env.rb so minitest
# and cucumber share the same deletion order.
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
  # rather than being cleaned up. features/support/env.rb orders it the same way.
  Corvid::ReferralFulfilmentReport.unscoped.delete_all
  Corvid::ReferralContactAttempt.unscoped.delete_all
  Corvid::AfterHoursIntake.unscoped.delete_all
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
end

# Reset state between tests
module ActiveSupport
  class TestCase
    setup do
      ActiveJob::Base.queue_adapter = :test
      Corvid::TenantContext.reset!
      Corvid.configure { |c| c.adapter = Corvid::Adapters::MockAdapter.new }
      clean_corvid_tables!
    end

    teardown do
      Corvid::TenantContext.reset!
    end

    private

    def with_tenant(identifier, &block)
      Corvid::TenantContext.with_tenant(identifier, &block)
    end
  end
end
