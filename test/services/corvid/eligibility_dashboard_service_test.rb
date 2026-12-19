# frozen_string_literal: true

require "test_helper"

class Corvid::EligibilityDashboardServiceTest < ActiveSupport::TestCase
  TENANT = "tenant-a"
  OTHER_TENANT = "tenant-b"
  AMBIENT_TENANT = "tenant-ambient"

  class RecordingEdiAdapter
    attr_reader :calls

    def initialize(response = nil, &handler)
      @calls = []
      @response = response
      @handler = handler
    end

    def check_eligibility_detailed(patient_identifier, payer_identifier)
      @calls << [ :check_eligibility_detailed, patient_identifier, payer_identifier ]
      return @handler.call(patient_identifier, payer_identifier) if @handler

      @response
    end
  end

  class IncompleteEdiAdapter
  end

  class StubBaseEdiAdapter < Corvid::Adapters::Base
  end

  class SecretBearingEdiAdapter
    def initialize
      @api_key = "sk-synthetic-secret-123"
      @endpoint = "https://user:synthetic-pass@edi.example.test/x"
    end

    def inspect
      "#<SecretBearingEdiAdapter @api_key=#{@api_key} @endpoint=#{@endpoint}>"
    end

    def to_s
      inspect
    end

    def check_eligibility_detailed(*)
      { eligible: true }
    end
  end

  class SyntheticEdiTimeout < StandardError
  end

  setup do
    @saved_edi_adapter = Corvid.configuration.edi_adapter
    @saved_phi_sanitizer = Corvid.configuration.phi_sanitizer
    Corvid.configuration.edi_adapter = nil
    Corvid::TenantContext.reset!
  end

  teardown do
    Corvid.configuration.edi_adapter = @saved_edi_adapter
    Corvid.configuration.phi_sanitizer = @saved_phi_sanitizer
    Corvid::TenantContext.reset!
  end

  # -- constants -------------------------------------------------------------

  test "defines contract constants" do
    assert_equal "pt-seed-001", Corvid::EligibilityDashboardService::DEMO_PATIENT_IDENTIFIER
    assert_equal "MOCK_PAYER", Corvid::EligibilityDashboardService::DEMO_PAYER_IDENTIFIER
    assert_equal 100, Corvid::EligibilityDashboardService::RECENT_CHECKS_MAX_LIMIT
  end

  test "NonSyntheticPatientError is an ArgumentError subclass" do
    assert Corvid::EligibilityDashboardService::NonSyntheticPatientError < ArgumentError
  end

  # -- shared tenant guards --------------------------------------------------

  %i[adapter_status recent_eligibility_checks demo_eligibility_check].each do |method|
    test "#{method} raises MissingTenantContextError for nil tenant" do
      Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
      assert_raises(Corvid::MissingTenantContextError) do
        public_send_service(method, tenant: nil)
      end
    end

    test "#{method} raises MissingTenantContextError for blank tenant" do
      Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
      assert_raises(Corvid::MissingTenantContextError) do
        public_send_service(method, tenant: "")
      end
    end

    test "#{method} raises MissingTenantContextError for whitespace tenant" do
      Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
      assert_raises(Corvid::MissingTenantContextError) do
        public_send_service(method, tenant: "  ")
      end
    end

    test "#{method} raises CrossTenantAccessError when ambient tenant conflicts" do
      Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
      assert_raises(Corvid::CrossTenantAccessError) do
        public_send_service(method, tenant: TENANT)
      end
    end

    test "#{method} allows matching ambient tenant" do
      Corvid::TenantContext.current_tenant_identifier = TENANT
      assert_nothing_raised do
        public_send_service(method, tenant: TENANT)
      end
    end
  end

  [ "tenant-a ", :"tenant-a" ].each do |near_miss_tenant|
    %i[adapter_status recent_eligibility_checks demo_eligibility_check].each do |method|
      test "#{method} raises CrossTenantAccessError for near-miss ambient tenant vs #{near_miss_tenant.inspect}" do
        Corvid::TenantContext.current_tenant_identifier = TENANT
        assert_raises(Corvid::CrossTenantAccessError) do
          public_send_service(method, tenant: near_miss_tenant)
        end
      end
    end
  end

  # -- adapter_status --------------------------------------------------------

  test "adapter_status when edi_adapter nil" do
    result = Corvid::EligibilityDashboardService.adapter_status(tenant: TENANT)
    assert_equal(
      {
        tenant: TENANT,
        adapter_class: nil,
        configured: false,
        status: "not_configured",
        last_error: nil
      },
      result
    )
  end

  test "adapter_status when adapter lacks check_eligibility_detailed" do
    Corvid.configuration.edi_adapter = IncompleteEdiAdapter.new
    result = Corvid::EligibilityDashboardService.adapter_status(tenant: TENANT)
    assert_equal "Corvid::EligibilityDashboardServiceTest::IncompleteEdiAdapter", result[:adapter_class]
    assert_equal false, result[:configured]
    assert_equal "not_configured", result[:status]
    assert_nil result[:last_error]
  end

  test "adapter_status when MockAdapter wired reports unknown never ok" do
    Corvid.configuration.edi_adapter = Corvid::Adapters::MockAdapter.new
    result = Corvid::EligibilityDashboardService.adapter_status(tenant: TENANT)
    assert_equal "Corvid::Adapters::MockAdapter", result[:adapter_class]
    assert_equal true, result[:configured]
    assert_equal "unknown", result[:status]
    refute_equal "ok", result[:status]
    assert_nil result[:last_error]
  end

  test "adapter_status when Base subclass inherits stub check_eligibility_detailed reports configured unknown" do
    Corvid.configuration.edi_adapter = StubBaseEdiAdapter.new
    result = Corvid::EligibilityDashboardService.adapter_status(tenant: TENANT)
    assert_equal "Corvid::EligibilityDashboardServiceTest::StubBaseEdiAdapter", result[:adapter_class]
    assert_equal true, result[:configured]
    assert_equal "unknown", result[:status]
  end

  test "adapter_status does not call check_eligibility_detailed" do
    fake = RecordingEdiAdapter.new({ eligible: true })
    Corvid.configuration.edi_adapter = fake
    Corvid::EligibilityDashboardService.adapter_status(tenant: TENANT)
    assert_empty fake.calls
  end

  test "adapter_status omits secrets from inspect and to_json" do
    Corvid.configuration.edi_adapter = SecretBearingEdiAdapter.new
    result = Corvid::EligibilityDashboardService.adapter_status(tenant: TENANT)
    serialized = "#{result.inspect}#{result.to_json}"
    refute_includes serialized, "sk-synthetic-secret-123"
    refute_includes serialized, "synthetic-pass"
    assert_equal "Corvid::EligibilityDashboardServiceTest::SecretBearingEdiAdapter", result[:adapter_class]
  end

  test "adapter_status reports nil adapter_class for anonymous adapter class" do
    anon = Class.new do
      def check_eligibility_detailed(*)
        { eligible: true }
      end
    end.new
    Corvid.configuration.edi_adapter = anon
    result = Corvid::EligibilityDashboardService.adapter_status(tenant: TENANT)
    assert_nil result[:adapter_class]
    refute_includes result.inspect, "#<"
  end

  # -- recent_eligibility_checks ---------------------------------------------

  test "recent_eligibility_checks returns audit log placeholder" do
    result = Corvid::EligibilityDashboardService.recent_eligibility_checks(tenant: TENANT, limit: 20)
    assert_equal TENANT, result[:tenant]
    assert_equal false, result[:available]
    assert_equal "audit log not available", result[:reason]
    assert_equal [], result[:checks]
    assert_instance_of Array, result[:checks]
  end

  test "recent_eligibility_checks accepts any limit in range" do
    result = Corvid::EligibilityDashboardService.recent_eligibility_checks(tenant: TENANT, limit: 100)
    assert_equal [], result[:checks]
  end

  [ 0, -1, 101, "20", nil ].each do |bad_limit|
    test "recent_eligibility_checks rejects invalid limit #{bad_limit.inspect}" do
      assert_raises(ArgumentError) do
        Corvid::EligibilityDashboardService.recent_eligibility_checks(tenant: TENANT, limit: bad_limit)
      end
    end
  end

  # -- demo_eligibility_check patient guard ----------------------------------

  [ "pt-real-999", "", nil, " pt-seed-001 " ].each do |bad_patient|
    test "demo_eligibility_check refuses non-seed patient #{bad_patient.inspect} before adapter call" do
      fake = RecordingEdiAdapter.new({ eligible: true })
      Corvid.configuration.edi_adapter = fake
      assert_raises(Corvid::EligibilityDashboardService::NonSyntheticPatientError) do
        Corvid::EligibilityDashboardService.demo_eligibility_check(
          tenant: TENANT,
          patient_identifier: bad_patient
        )
      end
      assert_empty fake.calls
    end
  end

  test "demo_eligibility_check cross-tenant refuses before adapter call" do
    fake = RecordingEdiAdapter.new({ eligible: true })
    Corvid.configuration.edi_adapter = fake
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    assert_raises(Corvid::CrossTenantAccessError) do
      Corvid::EligibilityDashboardService.demo_eligibility_check(
        tenant: TENANT,
        patient_identifier: Corvid::EligibilityDashboardService::DEMO_PATIENT_IDENTIFIER
      )
    end
    assert_empty fake.calls
  end

  [ nil, "" ].each do |blank_tenant|
    test "demo_eligibility_check raises MissingTenantContextError for blank tenant #{blank_tenant.inspect} before adapter call" do
      fake = RecordingEdiAdapter.new({ eligible: true })
      Corvid.configuration.edi_adapter = fake
      assert_raises(Corvid::MissingTenantContextError) do
        Corvid::EligibilityDashboardService.demo_eligibility_check(
          tenant: blank_tenant,
          patient_identifier: Corvid::EligibilityDashboardService::DEMO_PATIENT_IDENTIFIER
        )
      end
      assert_empty fake.calls
    end
  end

  test "demo_eligibility_check when edi_adapter nil" do
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: Corvid::EligibilityDashboardService::DEMO_PATIENT_IDENTIFIER
    )
    assert_equal(
      {
        tenant: TENANT,
        patient_identifier: "pt-seed-001",
        adapter_class: nil,
        outcome: "not_configured",
        eligible: nil,
        error: nil
      },
      result
    )
  end

  test "demo_eligibility_check with IncompleteEdiAdapter is not_configured without calling adapter" do
    Corvid.configuration.edi_adapter = IncompleteEdiAdapter.new
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal "not_configured", result[:outcome]
    assert_equal "Corvid::EligibilityDashboardServiceTest::IncompleteEdiAdapter", result[:adapter_class]
    assert_nil result[:eligible]
    assert_nil result[:error]
  end

  test "demo_eligibility_check calls adapter with patient then payer once" do
    fake = RecordingEdiAdapter.new({ eligible: true })
    Corvid.configuration.edi_adapter = fake
    Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal 1, fake.calls.length
    assert_equal [ :check_eligibility_detailed, "pt-seed-001", "MOCK_PAYER" ], fake.calls.first
  end

  test "demo_eligibility_check eligible true maps to eligible outcome" do
    Corvid.configuration.edi_adapter = RecordingEdiAdapter.new({ eligible: true })
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal "eligible", result[:outcome]
    assert_equal true, result[:eligible]
    assert_nil result[:error]
    assert_equal Set.new(%i[tenant patient_identifier adapter_class outcome eligible error]), result.keys.to_set
    refute result.key?(:payer_name)
  end

  [
    { eligible: false },
    { eligible: nil },
    { eligible: "yes" },
    {},
    nil,
    "not-a-hash"
  ].each do |adapter_answer|
    test "demo_eligibility_check not_confirmed for adapter answer #{adapter_answer.inspect}" do
      Corvid.configuration.edi_adapter = RecordingEdiAdapter.new(adapter_answer)
      result = Corvid::EligibilityDashboardService.demo_eligibility_check(
        tenant: TENANT,
        patient_identifier: "pt-seed-001"
      )
      assert_equal "not_confirmed", result[:outcome]
      assert_nil result[:eligible]
      assert_nil result[:error]
    end
  end

  test "demo_eligibility_check strips extra adapter keys from response" do
    Corvid.configuration.edi_adapter = RecordingEdiAdapter.new(
      {
        eligible: true,
        payer_name: "Secret Payer",
        plan_name: "Gold",
        coverage_start: Date.new(2025, 1, 1),
        coverage_end: Date.new(2025, 12, 31)
      }
    )
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal Set.new(%i[tenant patient_identifier adapter_class outcome eligible error]), result.keys.to_set
    refute_includes result.values.compact.map(&:to_s), "Secret Payer"
  end

  test "demo_eligibility_check rescues adapter error with default phi sanitizer" do
    Corvid.configuration.edi_adapter = RecordingEdiAdapter.new do
      raise SyntheticEdiTimeout, "timeout for TEST,PATIENT 001 ssn 0001"
    end
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal "error", result[:outcome]
    assert_nil result[:eligible]
    assert_equal SyntheticEdiTimeout.name, result[:error][:class]
    assert_equal "[REDACTED]", result[:error][:message]
    refute_includes result.inspect, "TEST,PATIENT 001"
  end

  test "demo_eligibility_check rescues Base subclass NotImplementedError as error outcome" do
    Corvid.configuration.edi_adapter = StubBaseEdiAdapter.new
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal "error", result[:outcome]
    assert_nil result[:eligible]
    assert_operator Corvid::Adapters::UnsupportedOperation, :<, NotImplementedError
    assert_equal "Corvid::Adapters::UnsupportedOperation", result[:error][:class]
    assert_equal "[REDACTED]", result[:error][:message]
  end

  test "demo_eligibility_check redacts when phi_sanitizer raises" do
    Corvid.configure { |c| c.phi_sanitizer = ->(_m) { raise "sanitizer down" } }
    Corvid.configuration.edi_adapter = RecordingEdiAdapter.new do
      raise SyntheticEdiTimeout, "raw secret payload 0001"
    end
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal "[REDACTED]", result[:error][:message]
    refute_includes result.inspect, "raw secret payload 0001"
  end

  test "demo_eligibility_check redacts when phi_sanitizer returns nil" do
    Corvid.configure { |c| c.phi_sanitizer = ->(_m) { nil } }
    Corvid.configuration.edi_adapter = RecordingEdiAdapter.new do
      raise SyntheticEdiTimeout, "leak-prone detail"
    end
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal "[REDACTED]", result[:error][:message]
  end

  test "demo_eligibility_check reports nil error class for anonymous StandardError subclass" do
    anonymous_error_class = Class.new(StandardError)
    Corvid.configuration.edi_adapter = RecordingEdiAdapter.new do
      raise anonymous_error_class, "anonymous adapter failure"
    end
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal "error", result[:outcome]
    assert_nil result[:error][:class]
  end

  test "demo_eligibility_check sets tenant context during adapter call and restores nil" do
    captured = []
    fake = RecordingEdiAdapter.new do
      captured << Corvid::TenantContext.current_tenant_identifier
      { eligible: true }
    end
    Corvid.configuration.edi_adapter = fake
    assert_nil Corvid::TenantContext.current_tenant_identifier

    Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )

    assert_equal [ TENANT ], captured
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  test "demo_eligibility_check not_confirmed for string-key eligible true in plain Hash" do
    Corvid.configuration.edi_adapter = RecordingEdiAdapter.new({ "eligible" => true })
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal "not_confirmed", result[:outcome]
    assert_nil result[:eligible]
    assert_nil result[:error]
  end

  test "demo_eligibility_check propagates RuntimeError when edi_adapter lookup fails" do
    Corvid.stub(:edi_adapter, proc { raise RuntimeError, "config broken" }) do
      assert_raises(RuntimeError) do
        Corvid::EligibilityDashboardService.demo_eligibility_check(
          tenant: TENANT,
          patient_identifier: "pt-seed-001"
        )
      end
    end
  end

  test "demo_eligibility_check uses configured phi_sanitizer for errors" do
    Corvid.configure { |c| c.phi_sanitizer = ->(_msg) { "sanitized-for-dashboard" } }
    Corvid.configuration.edi_adapter = RecordingEdiAdapter.new do
      raise SyntheticEdiTimeout, "timeout for TEST,PATIENT 001 ssn 0001"
    end
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal SyntheticEdiTimeout.name, result[:error][:class]
    assert_equal "sanitized-for-dashboard", result[:error][:message]
  end

  test "demo_eligibility_check MockAdapter without coverage is not_confirmed" do
    adapter = Corvid::Adapters::MockAdapter.new
    Corvid.configuration.edi_adapter = adapter
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal "not_confirmed", result[:outcome]
    assert_nil result[:eligible]
  end

  test "demo_eligibility_check MockAdapter after add_coverage is eligible" do
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.add_coverage(
      "pt-seed-001",
      payer_identifier: "MOCK_PAYER",
      eligible: true
    )
    Corvid.configuration.edi_adapter = adapter
    result = Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: TENANT,
      patient_identifier: "pt-seed-001"
    )
    assert_equal "eligible", result[:outcome]
    assert_equal true, result[:eligible]
  end

  private

  def public_send_service(method, tenant:)
    case method
    when :adapter_status
      Corvid::EligibilityDashboardService.adapter_status(tenant: tenant)
    when :recent_eligibility_checks
      Corvid::EligibilityDashboardService.recent_eligibility_checks(tenant: tenant)
    when :demo_eligibility_check
      Corvid::EligibilityDashboardService.demo_eligibility_check(
        tenant: tenant,
        patient_identifier: Corvid::EligibilityDashboardService::DEMO_PATIENT_IDENTIFIER
      )
    else
      raise ArgumentError, "unknown method #{method}"
    end
  end
end
