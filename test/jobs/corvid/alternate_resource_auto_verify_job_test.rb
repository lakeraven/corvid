# frozen_string_literal: true

require "test_helper"

module Corvid
  class AlternateResourceAutoVerifyJobTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    TENANT = "tnt_autoverify_job"
    OTHER_TENANT = "tnt_autoverify_job_other"
    FACILITY = "fac_autoverify_job"
    PATIENT = "pt_autoverify_job"

    setup do
      @verify_calls = []
      verify_calls = @verify_calls
      Corvid.adapter.define_singleton_method(:verify_eligibility) do |patient_identifier, resource_type|
        verify_calls << [ patient_identifier, resource_type, TenantContext.current_tenant_identifier ]
        { eligible: false }
      end
    end

    teardown do
      clear_enqueued_jobs
    end

    test "perform runs auto verification under the passed tenant" do
      referral = with_tenant(TENANT) { referral_in_alternate_resource_review! }

      AlternateResourceAutoVerifyJob.perform_now(referral.id, TENANT)

      assert_equal Corvid::AlternateResourceCheck::RESOURCE_TYPES.size,
        with_tenant(TENANT) { referral.alternate_resource_checks.count }
      assert_equal [ TENANT ], @verify_calls.map(&:last).uniq
    end

    test "wrong tenant argument performs no adapter calls and creates no rows" do
      referral = with_tenant(TENANT) { referral_in_alternate_resource_review! }

      assert_nothing_raised do
        AlternateResourceAutoVerifyJob.perform_now(referral.id, OTHER_TENANT)
      end

      assert_empty @verify_calls
      assert_equal 0, with_tenant(TENANT) { referral.alternate_resource_checks.count }
    end

    test "referral no longer in alternate_resource_review is a no-op" do
      referral = with_tenant(TENANT) { referral_in_alternate_resource_review! }
      with_tenant(TENANT) { referral.update_column(:status, "priority_assignment") }

      AlternateResourceAutoVerifyJob.perform_now(referral.id, TENANT)

      assert_empty @verify_calls
      assert_equal 0, with_tenant(TENANT) { referral.alternate_resource_checks.count }
    end

    test "missing referral id performs nothing and does not raise" do
      assert_nothing_raised do
        AlternateResourceAutoVerifyJob.perform_now(0, TENANT)
      end
      assert_empty @verify_calls
    end

    test "perform uses Corvid.adapter verify_eligibility for auto types" do
      referral = with_tenant(TENANT) { referral_in_alternate_resource_review! }

      AlternateResourceAutoVerifyJob.perform_now(referral.id, TENANT)

      assert_equal AlternateResourceCheck::AUTO_VERIFY_TYPES.sort,
        @verify_calls.map { |(_patient, type, _tenant)| type }.sort
      @verify_calls.each do |patient, _type, tenant|
        assert_equal PATIENT, patient
        assert_equal TENANT, tenant
      end
    end

    private

    def referral_in_alternate_resource_review!
      kase = Case.create!(
        patient_identifier: PATIENT,
        lifecycle_status: "intake",
        facility_identifier: FACILITY
      )
      PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_autoverify_job_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: "alternate_resource_review"
      )
    end
  end
end
