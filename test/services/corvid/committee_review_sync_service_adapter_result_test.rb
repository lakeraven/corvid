# frozen_string_literal: true

require "test_helper"

class Corvid::CommitteeReviewSyncServiceAdapterResultTest < ActiveSupport::TestCase
  TENANT = "tnt_adapter_result"
  SYNTHETIC_MARKER = "SYNTH-PT-0001"

  class ConfigurableAdapter
    attr_accessor :update_referral_return, :update_referral_raise
    attr_reader :calls

    def initialize(return_value: true)
      @update_referral_return = return_value
      @update_referral_raise = nil
      @calls = []
    end

    def update_referral(identifier, params)
      @calls << [ :update_referral, identifier, params ]
      raise @update_referral_raise if @update_referral_raise

      @update_referral_return
    end

    def fetch_text(token)
      "synthetic rationale for #{token}"
    end

    def verify_eligibility(_patient_identifier, _resource_type)
      { eligible: false }
    end
  end

  setup do
    @original_phi_sanitizer = Corvid.configuration.phi_sanitizer
    @original_logger = Rails.logger
    @log_output = StringIO.new
    Rails.logger = ActiveSupport::Logger.new(@log_output)

    Corvid.configure do |c|
      c.phi_sanitizer = ->(msg) { msg.to_s.gsub(SYNTHETIC_MARKER, "[REDACTED]") }
    end
  end

  teardown do
    Corvid.configure { |c| c.phi_sanitizer = @original_phi_sanitizer }
    Rails.logger = @original_logger
  end

  test "sync_decision adapter true leaves success true and exposes adapter_result" do
    with_tenant(TENANT) do
      review = create_denied_review
      fake = ConfigurableAdapter.new(return_value: true)
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      assert result[:success]
      assert_kind_of Corvid::AdapterResult, result[:adapter_result]
      assert result[:adapter_result].success?
    end
  end

  test "sync_decision adapter false preserves error and adapter_result metadata" do
    with_tenant(TENANT) do
      review = create_denied_review
      fake = ConfigurableAdapter.new(return_value: false)
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      refute result[:success]
      assert_equal "Backend update failed", result[:error]
      assert_equal :rejected, result[:code]
      assert_equal false, result[:retryable]
      assert result[:adapter_result].failure?
    end
  end

  test "sync_decision adapter nil is no_answer retryable failure" do
    with_tenant(TENANT) do
      review = create_deferred_review
      fake = ConfigurableAdapter.new(return_value: nil)
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      refute result[:success]
      assert_equal :no_answer, result[:code]
      assert_equal true, result[:retryable]
    end
  end

  test "sync_decision truthy hash success false is unexpected_return not success" do
    with_tenant(TENANT) do
      review = create_denied_review
      fake = ConfigurableAdapter.new(return_value: { success: false })
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      refute result[:success]
      assert_equal :unexpected_return, result[:code]
      refute result.key?(:synced_at)
      refute result.key?(:backend_status)
    end
  end

  test "sync_decision truthy hash success true is unexpected_return fail closed" do
    with_tenant(TENANT) do
      review = create_denied_review
      fake = ConfigurableAdapter.new(return_value: { success: true })
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      refute result[:success]
      assert_equal :unexpected_return, result[:code]
      refute result.key?(:synced_at)
      refute result.key?(:backend_status)
    end
  end

  test "sync_decision truthy string ok is unexpected_return fail closed" do
    with_tenant(TENANT) do
      review = create_denied_review
      fake = ConfigurableAdapter.new(return_value: "ok")
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      refute result[:success]
      assert_equal :unexpected_return, result[:code]
    end
  end

  test "sync_decision Timeout::Error is exception failure retryable with sanitized error" do
    with_tenant(TENANT) do
      review = create_denied_review
      fake = ConfigurableAdapter.new
      fake.update_referral_raise = Timeout::Error.new("timed out #{SYNTHETIC_MARKER}")
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      refute result[:success]
      assert_equal :exception, result[:code]
      assert_equal true, result[:retryable]
      refute_includes result[:error].to_s, SYNTHETIC_MARKER
    end
  end

  test "sync_decision RuntimeError with synthetic marker is not retryable and redacts marker from inspect" do
    with_tenant(TENANT) do
      review = create_denied_review
      fake = ConfigurableAdapter.new
      fake.update_referral_raise = RuntimeError.new("sync failed #{SYNTHETIC_MARKER}")
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      refute result[:success]
      assert_equal :exception, result[:code]
      assert_equal false, result[:retryable]
      refute_includes result.inspect, SYNTHETIC_MARKER
    end
  end

  test "sync_decision exception failure logs warning with code and no synthetic marker" do
    with_tenant(TENANT) do
      review = create_denied_review
      fake = ConfigurableAdapter.new
      fake.update_referral_raise = RuntimeError.new("sync failed #{SYNTHETIC_MARKER}")
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      service.sync_decision(review)

      log = @log_output.string
      assert_match(/exception/, log)
      refute_includes log, SYNTHETIC_MARKER
    end
  end

  test "sync_decision rejected false path logs warning with code and no synthetic marker" do
    with_tenant(TENANT) do
      review = create_denied_review
      fake = ConfigurableAdapter.new(return_value: false)
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      service.sync_decision(review)

      log = @log_output.string
      assert_match(/rejected/, log)
      refute_includes log, SYNTHETIC_MARKER
    end
  end

  test "sync_decision adapter exception result sanitizes error and log message" do
    with_tenant(TENANT) do
      review = create_denied_review
      fake = ConfigurableAdapter.new(
        return_value: Corvid::AdapterResult.failure(
          code: :exception,
          message: "raw #{SYNTHETIC_MARKER}",
          context: { note: SYNTHETIC_MARKER }
        )
      )
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      refute result[:success]
      refute_includes result[:error].to_s, SYNTHETIC_MARKER
      refute_includes result.inspect, SYNTHETIC_MARKER
      refute_includes @log_output.string, SYNTHETIC_MARKER
    end
  end

  test "sync_decision allocated forged adapter result fails closed" do
    with_tenant(TENANT) do
      review = create_denied_review
      forged = Corvid::AdapterResult.allocate
      forged.singleton_class.class_eval { def success? = true }
      fake = ConfigurableAdapter.new(return_value: forged)
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      assert_equal false, result[:success]
      assert_equal :unexpected_return, result[:code]
      refute result.key?(:synced_at)
      refute result.key?(:backend_status)
    end
  end

  test "sync_decision forged adapter result with non-scalar context is unexpected_return" do
    with_tenant(TENANT) do
      review = create_denied_review
      forged = Corvid::AdapterResult.allocate
      Corvid::AdapterResult.superclass.instance_method(:initialize).bind_call(
        forged,
        success: false,
        code: :rejected,
        message: "m",
        retryable: false,
        context: { names: [ "n #{SYNTHETIC_MARKER}" ] }
      )
      fake = ConfigurableAdapter.new(return_value: forged)
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      assert_equal false, result[:success]
      assert_equal :unexpected_return, result[:code]
      refute_includes result.inspect, SYNTHETIC_MARKER
      refute_includes @log_output.string, SYNTHETIC_MARKER
    end
  end

  test "sync_decision approved review with adapter true succeeds when blockers clear" do
    with_tenant(TENANT) do
      review = create_approved_review(exhaust: true)
      fake = ConfigurableAdapter.new(return_value: true)
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_decision(review)

      assert result[:success]
      assert result[:adapter_result].success?
    end
  end

  test "sync_and_apply! with truthy non-boolean adapter answer leaves backend unsynced" do
    with_tenant(TENANT) do
      review = create_approved_review_in_committee_review
      exhaust_alternate_resources!(review.prc_referral)

      global = Corvid::Adapters::MockAdapter.new
      Corvid.configure { |c| c.adapter = global }

      fake = ConfigurableAdapter.new(return_value: { success: true })
      service = Corvid::CommitteeReviewSyncService.new(adapter: fake)

      result = service.sync_and_apply!(review)

      refute result[:backend_synced]
      assert result[:sync_pending]
      refute result[:success]
      assert_equal true, result[:referral_updated]
      assert_equal 1, fake.calls.size
      update_call = fake.calls.find { |entry| entry.first == :update_referral }
      assert update_call
      assert update_call[2].key?(:committee_decision)
    end
  end

  private

  def create_referral
    c = Corvid::Case.create!(
      patient_identifier: "pt_ar_spec",
      lifecycle_status: "intake",
      facility_identifier: "fac_ar_spec"
    )
    Corvid::PrcReferral.create!(case: c, referral_identifier: "ref_#{SecureRandom.hex(4)}")
  end

  def create_approved_review(approved_amount: 50_000, exhaust: true)
    referral = create_referral
    referral.update!(status: "committee_review", medical_priority: 3, estimated_cost: approved_amount)
    Corvid.adapter.add_referral(
      referral.referral_identifier,
      patient_identifier: "pt_ar_spec",
      status: "committee_review",
      estimated_cost: approved_amount,
      emergent: false,
      urgent: false,
      chs_approval_status: "P",
      service_requested: "SYNTH_SVC"
    )
    exhaust_alternate_resources!(referral) if exhaust

    Corvid::CommitteeReview.create!(
      prc_referral: referral,
      committee_date: Date.current,
      decision: "approved",
      approved_amount: approved_amount,
      reviewer_identifier: "rv_ar_spec"
    )
  end

  def create_approved_review_in_committee_review(approved_amount: 50_000)
    referral = create_referral
    referral.update!(status: "committee_review", medical_priority: 3, estimated_cost: approved_amount)
    Corvid.adapter.add_referral(
      referral.referral_identifier,
      patient_identifier: "pt_ar_spec",
      status: "committee_review",
      estimated_cost: approved_amount,
      emergent: false,
      urgent: false,
      chs_approval_status: "P",
      service_requested: "SYNTH_SVC"
    )

    Corvid::CommitteeReview.create!(
      prc_referral: referral,
      committee_date: Date.current,
      decision: "approved",
      approved_amount: approved_amount,
      reviewer_identifier: "rv_ar_spec"
    )
  end

  def create_denied_review(rationale_text: "Synthetic denial rationale")
    referral = create_referral
    Corvid.adapter.add_referral(
      referral.referral_identifier,
      patient_identifier: "pt_ar_spec",
      status: "pending",
      estimated_cost: 50_000,
      emergent: false,
      urgent: false,
      chs_approval_status: "P",
      service_requested: "SYNTH_SVC"
    )

    rationale_token = Corvid.adapter.store_text(
      case_token: "ct_ar_spec",
      kind: :rationale,
      text: rationale_text
    )

    Corvid::CommitteeReview.create!(
      prc_referral: referral,
      committee_date: Date.current,
      decision: "denied",
      rationale_token: rationale_token,
      appeal_instructions_token: "ai_ar_spec",
      reviewer_identifier: "rv_ar_spec"
    )
  end

  def create_deferred_review(rationale_text: "Synthetic deferral rationale")
    referral = create_referral
    Corvid.adapter.add_referral(
      referral.referral_identifier,
      patient_identifier: "pt_ar_spec",
      status: "pending",
      estimated_cost: 50_000,
      emergent: false,
      urgent: false,
      chs_approval_status: "P",
      service_requested: "SYNTH_SVC"
    )

    rationale_token = Corvid.adapter.store_text(
      case_token: "ct_ar_spec",
      kind: :rationale,
      text: rationale_text
    )

    Corvid::CommitteeReview.create!(
      prc_referral: referral,
      committee_date: Date.current,
      decision: "deferred",
      rationale_token: rationale_token,
      reviewer_identifier: "rv_ar_spec"
    )
  end
end
