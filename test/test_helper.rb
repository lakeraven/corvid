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
  Corvid::AlternateResourcePolicy.unscoped.delete_all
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
  Corvid::PrcReferral.unscoped.delete_all
  Corvid::CaseProgram.unscoped.delete_all
  Corvid::Case.unscoped.delete_all
  Corvid::CareTeamMember.unscoped.delete_all
  Corvid::CareTeam.unscoped.delete_all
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

    # corvid#328: the database's own clock. A policy's recorded moments
    # (created_at, expires_on_recorded_at) come from it, so travel_to does
    # not move them, and an as_of is placed against it.
    def database_now
      ActiveRecord::Base.connection.select_value("SELECT clock_timestamp()").in_time_zone
    end

    # corvid#328, TEST FIXTURES ONLY: arranges a historical policy by moving
    # a just-created policy's recorded moments back to `to` (created_at,
    # updated_at, and expires_on_recorded_at when the policy was created
    # with an expiry). It uses a class-level update_all, which bypasses the
    # model; no application code does this. Use it before any retirement:
    # a later recorded expiry is refused.
    def backdate_policy_recording!(policy, to:)
      stored = Corvid::AlternateResourcePolicy.unscoped.where(id: policy.id)
      created_at, recorded_at = stored.pick(:created_at, :expires_on_recorded_at)
      unless recorded_at.nil? || recorded_at == created_at
        raise ArgumentError, "backdate a policy before retiring it, not after"
      end

      stored.update_all(created_at: to, updated_at: to, expires_on_recorded_at: recorded_at && to)
      policy.reload
    end
  end
end
