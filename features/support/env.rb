# frozen_string_literal: true

ENV["RAILS_ENV"] = "test"

# Load the dummy app (engine test host), not cucumber/rails which
# expects config/environment at project root.
require_relative "../../test/dummy/config/environment"
require "active_support/testing/time_helpers"
require "active_job"
require "active_job/test_helper"
require "minitest/assertions"
require_relative "alternate_resource_exhaustion_helper"

World(Minitest::Assertions)
World(ActiveSupport::Testing::TimeHelpers)
World(ActiveJob::TestHelper)

def assertions
  @assertions ||= 0
end

def assertions=(value)
  @assertions = value
end

# Reset tenant context and adapter between scenarios, and clean up after
# the suite so the shared test DB is left empty for subsequent rake test
# runs (cucumber scenarios are not wrapped in transactions).
def clean_corvid_tables!
  # Order matters due to foreign keys.
  Corvid::FmapDetermination.unscoped.delete_all
  Corvid::FacilityAuthority.unscoped.delete_all
  Corvid::FmapRule.unscoped.delete_all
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
  Corvid::ReferralFulfilmentReport.unscoped.delete_all
  Corvid::ReferralContactAttempt.unscoped.delete_all
  Corvid::AfterHoursIntake.unscoped.delete_all
  Corvid::MedicaidRenewal.unscoped.delete_all
  if Corvid.const_defined?(:IsdeaaCostEntry, false)
    Corvid::IsdeaaCostEntry.unscoped.delete_all
  end
  Corvid::PrcOverpaymentAnalysis.unscoped.delete_all
  Corvid::PrcPayment.unscoped.delete_all
  Corvid::PrcObligation.unscoped.delete_all
  Corvid::Task.unscoped.delete_all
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

After do
  travel_back
end

Before do
  ActiveJob::Base.queue_adapter = :test
  Corvid::PrcFacilityDictionary.reset!
  Corvid::TenantContext.reset!
  # Replace adapter with fresh instance to discard any singleton methods
  # added by scenarios (e.g., mocking submit_claim to raise).
  Corvid.configure { |c| c.adapter = Corvid::Adapters::MockAdapter.new }
  # ProgramRegistry is process-global; reset to defaults so scenario-level
  # host registrations (e.g. "access_bh") don't leak into later scenarios.
  Corvid::ProgramRegistry.reset!
  clean_corvid_tables!
end

# Final sweep so a subsequent `rake test` (against the same test DB)
# doesn't observe residue from the last scenario. Runs once at the end
# of the suite, not per-scenario — the Before hook already guarantees
# intra-suite isolation, so doubling up in an After would just double
# the per-scenario DELETE cost.
AfterAll do
  clean_corvid_tables!
end
