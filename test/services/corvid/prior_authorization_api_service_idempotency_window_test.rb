# frozen_string_literal: true

require "test_helper"

class Corvid::PriorAuthorizationApiServiceIdempotencyWindowTest < ActiveSupport::TestCase
  # A keyed claim commits outside the fixture transaction.
  self.use_transactional_tests = false

  TENANT = "tnt_idem_gate"
  FACILITY = "fac_idem_gate"
  PATIENT = "pt-idem-gate"
  IDEM_KEY = "550e8400-e29b-41d4-a716-4466554400b2"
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

  test "a pending result identifier may still be in progress and replays after the local commit" do
    with_tenant(TENANT) do
      with_counting_adapter do |adapter|
        response = submit_with_facility
        sync = Corvid::SyncOperation.find_by!(idempotency_key: IDEM_KEY)
        referral = sync.prc_referral
        result_identifier = sync.result_identifier

        # The window after the external identifier is stored and before the
        # local case, referral, and completion commit.
        sync.update_columns(state: "pending", completed_at: nil, prc_referral_id: nil)

        error = assert_raises(SERVICE::SubmissionNotRecorded) { submit_with_facility }

        assert_kind_of SERVICE::SubmissionOutcomeUnknown, error
        assert_equal SERVICE::SUBMISSION_NOT_RECORDED_MESSAGE, error.message
        assert_includes error.message, "external submission was made"
        assert_includes error.message, "has not been committed"
        assert_includes error.message, "may still be in progress"
        assert_includes error.message, "do not resubmit"
        refute_match(/reconcil/i, error.message)
        assert_not_includes error.message, result_identifier
        assert_not_includes error.message, PATIENT
        assert_equal 1, adapter.create_referral_count
        assert_equal "pending", sync.reload.state
        assert_equal result_identifier, sync.result_identifier

        sync.complete!(prc_referral: referral)

        replay = submit_with_facility
        assert_equal response[:id], replay[:id]
        assert_equal 1, adapter.create_referral_count
        assert_equal 1, Corvid::PrcReferral.count
        assert_equal "completed", sync.reload.state
        assert_equal referral.id, sync.prc_referral_id
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end

  test "idempotency key with a trailing NUL is rejected before adapter or domain writes" do
    assert_idempotency_key_rejected("k-nul\0")
  end

  test "UTF-7 idempotency key is rejected before adapter or domain writes" do
    key = String.new("k-utf7", encoding: Encoding::UTF_7)
    assert_predicate key.encoding, :dummy?
    refute_predicate key.encoding, :ascii_compatible?

    assert_idempotency_key_rejected(key)
  end

  private

  def build_fhir_claim
    {
      resourceType: "Claim",
      status: "active",
      use: "preauthorization",
      patient: { reference: "Patient/#{PATIENT}" },
      provider: { reference: "Practitioner/pr-idem-gate" },
      total: { value: 3000, currency: "USD" },
      item: [ { productOrService: "MRI" } ]
    }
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

  def assert_idempotency_key_rejected(idempotency_key)
    with_tenant(TENANT) do
      with_counting_adapter do |adapter|
        before = [
          Corvid::SyncOperation.count,
          Corvid::PrcReferral.count,
          Corvid::Case.count
        ]

        error = assert_raises(ArgumentError) do
          submit_with_facility(idempotency_key: idempotency_key)
        end

        assert_equal SERVICE::IDEMPOTENCY_KEY_ARGUMENT, error.message
        assert_not_includes error.message, PATIENT
        assert_not_includes error.message, "k-nul"
        assert_not_includes error.message, "k-utf7"
        assert_nil error.cause
        assert_equal 0, adapter.create_referral_count
        assert_equal before, [
          Corvid::SyncOperation.count,
          Corvid::PrcReferral.count,
          Corvid::Case.count
        ]
      end
    ensure
      Corvid::TenantContext.reset!
    end
  end
end
