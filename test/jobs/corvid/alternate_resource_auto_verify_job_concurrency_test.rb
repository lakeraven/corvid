# frozen_string_literal: true

require "test_helper"

module Corvid
  class AlternateResourceAutoVerifyJobConcurrencyTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    self.use_transactional_tests = false

    WAIT_SECONDS = 15

    TENANT = "tnt_autoverify_job_concurrency"
    FACILITY = "fac_autoverify_job_concurrency"
    PATIENT = "pt_autoverify_job_concurrency"

    setup do
      @created_referral_ids = []
    end

    teardown do
      Corvid.reset_configuration!
      clear_enqueued_jobs
      delete_created_fixture_rows!
    end

    test "two concurrent runs for the same referral call each payer at most once" do
      referral = with_tenant(TENANT) { build_referral_in_alternate_resource_review! }
      referral_id = referral.id

      verify_calls = []
      verify_calls_mutex = Mutex.new
      first_call_pending = true
      first_call_mutex = Mutex.new
      blocked_queue = Queue.new
      continue_queue = Queue.new

      Corvid.adapter.define_singleton_method(:verify_eligibility) do |patient_identifier, resource_type|
        verify_calls_mutex.synchronize { verify_calls << resource_type }

        should_block = false
        first_call_mutex.synchronize do
          if first_call_pending
            first_call_pending = false
            should_block = true
          end
        end

        if should_block
          blocked_queue << true
          released = continue_queue.pop(timeout: WAIT_SECONDS)
          raise "timed out waiting to release first concurrent job" unless released
        end

        { eligible: false }
      end

      job_a_error = nil
      job_a = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Corvid::TenantContext.with_tenant(TENANT) do
            AlternateResourceAutoVerifyJob.perform_now(referral_id, TENANT)
          end
        rescue => e
          job_a_error = e
        end
      end

      blocked = blocked_queue.pop(timeout: WAIT_SECONDS)
      assert blocked, "timed out waiting for job A to block inside verify_eligibility"

      ActiveRecord::Base.connection_pool.with_connection do
        Corvid::TenantContext.with_tenant(TENANT) do
          AlternateResourceAutoVerifyJob.perform_now(referral_id, TENANT)
        end
      end

      continue_queue << true
      assert job_a.join(WAIT_SECONDS), "job A thread did not finish"
      assert_nil job_a_error, "job A raised #{job_a_error.class}: #{job_a_error}"

      AlternateResourceCheck::AUTO_VERIFY_TYPES.each do |type|
        count = verify_calls.count(type)
        assert_operator count, :<=, 1,
          "expected at most one adapter call for #{type}, got #{count} in #{verify_calls.inspect}"
      end

      with_tenant(TENANT) do
        assert_equal AlternateResourceCheck::RESOURCE_TYPES.size,
          PrcReferral.find(referral_id).alternate_resource_checks.count
      end
    end

    test "adapter verify_eligibility runs with no open transaction" do
      referral = with_tenant(TENANT) { build_referral_in_alternate_resource_review! }
      open_transactions_during_calls = []

      Corvid.adapter.define_singleton_method(:verify_eligibility) do |patient_identifier, resource_type|
        open_transactions_during_calls << ActiveRecord::Base.connection.open_transactions
        { eligible: false }
      end

      AlternateResourceAutoVerifyJob.perform_now(referral.id, TENANT)

      refute_empty open_transactions_during_calls,
                   "expected at least one verify_eligibility call"
      open_transactions_during_calls.each_with_index do |count, index|
        assert_equal 0, count,
          "expected zero open transactions during call #{index + 1}, got #{count}"
      end
    end

    private

    def delete_created_fixture_rows!
      ids = @created_referral_ids
      return if ids.blank?

      CommitteeReview.unscoped.where(prc_referral_id: ids).delete_all
      AlternateResourceCheck.unscoped.where(prc_referral_id: ids).delete_all
      EligibilityChecklist.unscoped.where(prc_referral_id: ids).delete_all
      case_ids = PrcReferral.unscoped.where(id: ids).pluck(:case_id)
      ReferralStatusSync.unscoped.where(prc_referral_id: ids).delete_all
      PrcReferral.unscoped.where(id: ids).delete_all
      Case.unscoped.where(id: case_ids).delete_all
      @created_referral_ids = []
    end

    def build_referral_in_alternate_resource_review!
      kase = Case.create!(
        patient_identifier: PATIENT,
        lifecycle_status: "intake",
        facility_identifier: FACILITY
      )
      referral = PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_autoverify_conc_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: "alternate_resource_review"
      )
      @created_referral_ids << referral.id
      referral
    end
  end
end
