# frozen_string_literal: true

require "test_helper"

class Corvid::PriorAuthorizationApiServiceIdempotencyFailureTest < ActiveSupport::TestCase
  # A keyed claim must commit before the external call. The fixture
  # transaction is already open, so these examples run without it.
  self.use_transactional_tests = false

  TENANT = "tnt_idem"
  FACILITY = "fac_idem"
  PATIENT = "pt-idem-001"
  IDEM_KEY = "550e8400-e29b-41d4-a716-446655440000"
  SERVICE = Corvid::PriorAuthorizationApiService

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
    Corvid.configure { |config| config.adapter = adapter }
    yield adapter
  ensure
    Corvid.configure { |config| config.adapter = original }
  end

  def submit_with_facility(idempotency_key: IDEM_KEY, claim: build_fhir_claim)
    Corvid::TenantContext.current_facility_identifier = FACILITY
    SERVICE.submit_from_claim(claim, idempotency_key: idempotency_key)
  end

  test "non-string idempotency key is rejected before adapter or domain writes" do
    with_tenant(TENANT) do
      with_counting_adapter do |adapter|
        error = assert_raises(ArgumentError) do
          submit_with_facility(idempotency_key: 12)
        end

        assert_equal SERVICE::IDEMPOTENCY_KEY_ARGUMENT, error.message
        assert_not_includes error.message, PATIENT
        assert_equal 0, adapter.create_referral_count
        assert_equal 0, Corvid::SyncOperation.count
        assert_equal 0, Corvid::PrcReferral.count
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "invalid patient reference is reported before a blank idempotency key" do
    with_tenant(TENANT) do
      with_counting_adapter do |adapter|
        claim = build_fhir_claim(patient: { reference: "Patient/" })

        error = assert_raises(ArgumentError) do
          submit_with_facility(claim: claim, idempotency_key: "")
        end

        assert_includes error.message, "patient reference"
        assert_equal 0, adapter.create_referral_count
        assert_equal 0, Corvid::SyncOperation.count
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "surrounding whitespace is not a distinct idempotency key" do
    with_tenant(TENANT) do
      with_counting_adapter do |adapter|
        first = submit_with_facility(idempotency_key: "  #{IDEM_KEY}  ")
        second = submit_with_facility(idempotency_key: IDEM_KEY)

        assert_equal first[:id], second[:id]
        assert_equal 1, adapter.create_referral_count
        assert_equal 1, Corvid::SyncOperation.count
        assert_equal IDEM_KEY, Corvid::SyncOperation.find_by!(idempotency_key: IDEM_KEY).idempotency_key
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "request digest is the keyed HMAC of the canonical claim and not an unkeyed hash" do
    with_tenant(TENANT) do
      with_counting_adapter do |_adapter|
        submit_with_facility
        sync = Corvid::SyncOperation.find_by!(idempotency_key: IDEM_KEY)
        payload = {
          "estimated_cost" => 3000,
          "facility_identifier" => FACILITY,
          "patient_identifier" => PATIENT,
          "provider_identifier" => "pr-idem-001",
          "service_description" => "MRI"
        }
        canonical = JSON.generate(payload)
        key = Rails.application.key_generator.generate_key(SERVICE::REQUEST_DIGEST_SALT, 32)

        assert_equal OpenSSL::HMAC.hexdigest("SHA256", key, canonical), sync.request_digest
        assert_not_equal Digest::SHA256.hexdigest(canonical), sync.request_digest
        assert_not_includes sync.request_digest, PATIENT
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "completed claim whose referral cannot be loaded fails closed without another adapter call" do
    with_tenant(TENANT) do
      with_counting_adapter do |adapter|
        submit_with_facility
        sync = Corvid::SyncOperation.find_by!(idempotency_key: IDEM_KEY)
        sync.update_columns(prc_referral_id: nil)
        referral_count = Corvid::PrcReferral.count

        error = assert_raises(SERVICE::SubmissionOutcomeUnknown) do
          submit_with_facility
        end

        assert_equal SERVICE::OUTCOME_UNKNOWN_MESSAGE, error.message
        assert_not_includes error.message, PATIENT
        assert_equal 1, adapter.create_referral_count
        assert_equal referral_count, Corvid::PrcReferral.count
        assert_equal "completed", sync.reload.state
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "local failure after the adapter returns leaves the external identifier on the pending row" do
    with_tenant(TENANT) do
      with_counting_adapter do |adapter|
        Corvid::PrcReferral.stub(:create!, proc { raise StandardError, "synthetic local failure" }) do
          error = assert_raises(StandardError) { submit_with_facility }
          assert_equal "synthetic local failure", error.message
        end

        assert_equal 1, adapter.create_referral_count
        assert_equal 0, Corvid::PrcReferral.count
        assert_equal 0, Corvid::Case.count
        sync = Corvid::SyncOperation.find_by!(idempotency_key: IDEM_KEY)
        assert_equal "pending", sync.state
        assert_match(/\Arf_/, sync.result_identifier)

        error = assert_raises(SERVICE::SubmissionOutcomeUnknown) { submit_with_facility }
        assert_equal SERVICE::OUTCOME_UNKNOWN_MESSAGE, error.message
        assert_equal 1, adapter.create_referral_count
        assert_equal 0, Corvid::PrcReferral.count
        assert_equal "pending", sync.reload.state
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "keyed submit inside an open transaction raises before the adapter or any write" do
    assert_keyed_submit_refused do
      Corvid::SyncOperation.transaction do
        submit_with_facility
      end
    end
  end

  test "keyed submit inside a non-joinable transaction raises before the adapter or any write" do
    assert_keyed_submit_refused do
      Corvid::SyncOperation.transaction(joinable: false) do
        submit_with_facility
      end
    end
  end

  test "submit without an idempotency key still runs inside an open transaction" do
    with_tenant(TENANT) do
      with_counting_adapter do |adapter|
        response = nil
        Corvid::SyncOperation.transaction do
          response = submit_with_facility(idempotency_key: nil)
        end

        assert_equal 1, adapter.create_referral_count
        assert_equal 0, Corvid::SyncOperation.count
        assert_equal 1, Corvid::PrcReferral.count
        assert_equal response[:id], Corvid::PrcReferral.last.referral_identifier
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  private

  def assert_keyed_submit_refused
    with_tenant(TENANT) do
      with_counting_adapter do |adapter|
        before = domain_counts

        error = assert_raises(Corvid::SyncOperation::OpenTransaction) { yield }

        assert_equal Corvid::SyncOperation::OPEN_TRANSACTION_MESSAGE, error.message
        assert_not_includes error.message, PATIENT
        assert_not_includes error.message, IDEM_KEY
        assert_equal 0, adapter.create_referral_count
        assert_equal before, domain_counts
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  def domain_counts
    [
      Corvid::SyncOperation.count,
      Corvid::PrcReferral.count,
      Corvid::Case.count
    ]
  end
end
