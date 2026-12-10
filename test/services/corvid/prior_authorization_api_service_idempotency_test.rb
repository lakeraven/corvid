# frozen_string_literal: true

require "test_helper"

class Corvid::PriorAuthorizationApiServiceIdempotencyTest < ActiveSupport::TestCase
  # Pending idempotency claim must commit before the external adapter call.
  self.use_transactional_tests = false

  TENANT_A = "tnt_idem"
  TENANT_B = "tnt_idem_other"
  FACILITY = "fac_idem"
  PATIENT = "pt-idem-001"
  IDEM_KEY = "550e8400-e29b-41d4-a716-446655440000"

  class CountingMockAdapter < Corvid::Adapters::MockAdapter
    attr_reader :create_referral_count

    def initialize
      super
      @create_referral_count = 0
    end

    def create_referral(patient_identifier, params)
      @create_referral_count += 1
      super
    end
  end

  class FailingCreateReferralAdapter < Corvid::Adapters::MockAdapter
    def create_referral(_patient_identifier, _params)
      raise StandardError, "synthetic adapter failure"
    end
  end

  def build_fhir_claim(overrides = {})
    {
      resourceType: "Claim",
      status: "active",
      use: "preauthorization",
      patient: { reference: "Patient/#{PATIENT}" },
      provider: { reference: "Practitioner/pr-idem-001" },
      total: { value: 3000, currency: "USD" },
      item: [ { productOrService: "MRI" } ]
    }.merge(overrides)
  end

  def with_counting_adapter
    original = Corvid.adapter
    adapter = CountingMockAdapter.new
    Corvid.configure { |c| c.adapter = adapter }
    yield adapter
  ensure
    Corvid.configure { |c| c.adapter = original }
  end

  def submit_with_facility(idempotency_key: IDEM_KEY, claim: build_fhir_claim, **kwargs)
    Corvid::TenantContext.current_facility_identifier = FACILITY
    Corvid::PriorAuthorizationApiService.submit_from_claim(
      claim,
      idempotency_key: idempotency_key,
      **kwargs
    )
  end

  test "submit_from_claim without idempotency key does not record a SyncOperation" do
    with_tenant(TENANT_A) do
      Corvid::TenantContext.current_facility_identifier = FACILITY
      Corvid::PriorAuthorizationApiService.submit_from_claim(build_fhir_claim)
      assert_equal 0, Corvid::SyncOperation.count
    ensure
      Corvid::TenantContext.reset!
    end
  end

  [ "", "   " ].each do |blank_key|
    test "submit_from_claim rejects blank idempotency key #{blank_key.inspect} before adapter or domain writes" do
      with_tenant(TENANT_A) do
        with_counting_adapter do |adapter|
          referral_count = Corvid::PrcReferral.count
          case_count = Corvid::Case.count
          sync_count = Corvid::SyncOperation.count

          error = assert_raises(ArgumentError) do
            submit_with_facility(idempotency_key: blank_key)
          end
          refute_empty error.message

          assert_equal 0, adapter.create_referral_count
          assert_equal referral_count, Corvid::PrcReferral.count
          assert_equal case_count, Corvid::Case.count
          assert_equal sync_count, Corvid::SyncOperation.count
        end
      ensure
        Corvid::TenantContext.reset!
      end
    end
  end

  test "first submit with idempotency key calls adapter once and completes SyncOperation" do
    with_tenant(TENANT_A) do
      with_counting_adapter do |adapter|
        response = submit_with_facility

        assert_equal 1, adapter.create_referral_count

        sync = Corvid::SyncOperation.find_by!(idempotency_key: IDEM_KEY)
        assert_equal "pas_submit", sync.operation
        assert_equal "completed", sync.state
        assert_equal response[:id], sync.result_identifier
        refute_nil sync.prc_referral_id
        refute_nil sync.completed_at
        assert_equal sync.prc_referral_id, Corvid::PrcReferral.find_by!(referral_identifier: response[:id]).id
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "retry with same idempotency key and same claim is a no-op on adapter and domain" do
    with_tenant(TENANT_A) do
      with_counting_adapter do |adapter|
        first = submit_with_facility
        referral_count = Corvid::PrcReferral.count
        case_count = Corvid::Case.count
        sync_count = Corvid::SyncOperation.count

        second = submit_with_facility

        assert_equal 1, adapter.create_referral_count
        assert_equal first[:id], second[:id]
        assert_equal referral_count, Corvid::PrcReferral.count
        assert_equal case_count, Corvid::Case.count
        assert_equal sync_count, Corvid::SyncOperation.count
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "same idempotency key with different claim raises IdempotencyKeyConflict without adapter call" do
    with_tenant(TENANT_A) do
      with_counting_adapter do |adapter|
        submit_with_facility
        altered = build_fhir_claim(total: { value: 9999, currency: "USD" })
        referral_count = Corvid::PrcReferral.count
        sync_count = Corvid::SyncOperation.count

        error = assert_raises(Corvid::PriorAuthorizationApiService::IdempotencyKeyConflict) do
          submit_with_facility(claim: altered)
        end

        assert_equal 1, adapter.create_referral_count
        assert_equal referral_count, Corvid::PrcReferral.count
        assert_equal sync_count, Corvid::SyncOperation.count
        refute_includes error.message, PATIENT
        refute_includes error.message, "9999"
        refute_includes error.message, "MRI"
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "pending SyncOperation for key raises SubmissionOutcomeUnknown without adapter call" do
    with_tenant(TENANT_A) do
      with_counting_adapter do |adapter|
        Corvid::SyncOperation.create!(
          operation: "pas_submit",
          idempotency_key: IDEM_KEY,
          state: "pending",
          request_digest: "synthetic-pending-digest"
        )
        referral_count = Corvid::PrcReferral.count

        error = assert_raises(Corvid::PriorAuthorizationApiService::SubmissionOutcomeUnknown) do
          submit_with_facility
        end

        assert_equal 0, adapter.create_referral_count
        assert_equal referral_count, Corvid::PrcReferral.count
        refute_includes error.message, PATIENT
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "adapter failure leaves pending SyncOperation and retry fails closed without adapter call" do
    with_tenant(TENANT_A) do
      Corvid.configure { |c| c.adapter = FailingCreateReferralAdapter.new }
      Corvid::TenantContext.current_facility_identifier = FACILITY

      assert_raises(StandardError) do
        Corvid::PriorAuthorizationApiService.submit_from_claim(
          build_fhir_claim,
          idempotency_key: IDEM_KEY
        )
      end

      assert_equal 0, Corvid::PrcReferral.count
      sync = Corvid::SyncOperation.find_by!(idempotency_key: IDEM_KEY)
      assert_equal "pending", sync.state

      counting = CountingMockAdapter.new
      Corvid.configure { |c| c.adapter = counting }

      assert_raises(Corvid::PriorAuthorizationApiService::SubmissionOutcomeUnknown) do
        Corvid::PriorAuthorizationApiService.submit_from_claim(
          build_fhir_claim,
          idempotency_key: IDEM_KEY
        )
      end

      assert_equal 0, counting.create_referral_count
      assert_equal 0, Corvid::PrcReferral.count
      sync.reload
      assert_equal "pending", sync.state
    ensure
      Corvid::TenantContext.reset!
      Corvid.configure { |c| c.adapter = Corvid::Adapters::MockAdapter.new }
    end
  end

  test "idempotency keys are scoped per tenant" do
    key = "550e8400-e29b-41d4-a716-446655440099"

    with_tenant(TENANT_A) do
      with_counting_adapter do |adapter_a|
        Corvid::TenantContext.current_facility_identifier = FACILITY
        Corvid::PriorAuthorizationApiService.submit_from_claim(build_fhir_claim, idempotency_key: key)
        assert_equal 1, adapter_a.create_referral_count
      end
    ensure
      Corvid::TenantContext.reset!
    end

    with_tenant(TENANT_B) do
      with_counting_adapter do |adapter_b|
        Corvid::TenantContext.current_facility_identifier = FACILITY
        Corvid::PriorAuthorizationApiService.submit_from_claim(build_fhir_claim, idempotency_key: key)
        assert_equal 1, adapter_b.create_referral_count
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "request_digest does not store patient identifier in clear" do
    with_tenant(TENANT_A) do
      with_counting_adapter do |_adapter|
        submit_with_facility
        sync = Corvid::SyncOperation.find_by!(idempotency_key: IDEM_KEY)
        refute_includes sync.request_digest.to_s, PATIENT
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end
end
