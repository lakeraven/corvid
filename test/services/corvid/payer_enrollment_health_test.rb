# frozen_string_literal: true

require "test_helper"

class Corvid::PayerEnrollmentHealthTest < ActiveSupport::TestCase
  TENANT = "tenant-a"
  PAYER_NORTH = "Synthetic Payer North"

  host = Corvid::AdapterHealthPayerEnrollmentTest
  unless host.const_defined?(:RecordingPayerEnrollmentReader, false)
    require File.expand_path("adapter_health_payer_enrollment_test", __dir__)
  end
  RecordingPayerEnrollmentReader = host::RecordingPayerEnrollmentReader

  # -- NullPayerEnrollmentReader exact vs subclass ----------------------------

  class RejectingNullSubclass < Corvid::NullPayerEnrollmentReader
    def payers(tenant:)
      [ PAYER_NORTH ]
    end

    def status(tenant:, payer:, transaction_type:)
      "REJECTED"
    end
  end

  test "report ok for NullPayerEnrollmentReader subclass that supplies payers" do
    report = Corvid::PayerEnrollmentHealth.report(
      tenant: TENANT,
      reader: RejectingNullSubclass.new
    )

    assert_equal "ok", report[:status]
    assert_equal 1, report[:payers].size
    assert_equal PAYER_NORTH, report[:payers][0][:payer]
    report[:payers][0][:enrollments].each_value do |status|
      assert_equal "REJECTED", status
    end
  end

  test "report not_configured only for exact NullPayerEnrollmentReader instance" do
    report = Corvid::PayerEnrollmentHealth.report(
      tenant: TENANT,
      reader: Corvid::NullPayerEnrollmentReader.new
    )

    assert_equal({ status: "not_configured", payers: [] }, report)
  end

  # -- tenant guards on public report ----------------------------------------

  [ nil, "", "  " ].each do |bad_tenant|
    test "report raises MissingTenantContextError for #{bad_tenant.inspect} tenant before reader" do
      reader = RecordingPayerEnrollmentReader.new(payers_list: [ PAYER_NORTH ])
      assert_raises(Corvid::MissingTenantContextError) do
        Corvid::PayerEnrollmentHealth.report(tenant: bad_tenant, reader: reader)
      end
      assert_empty reader.payers_calls
      assert_empty reader.status_calls
    end
  end

  test "report raises ArgumentError for symbol tenant before reader" do
    reader = RecordingPayerEnrollmentReader.new(payers_list: [ PAYER_NORTH ])
    assert_raises(ArgumentError) do
      Corvid::PayerEnrollmentHealth.report(tenant: :"tenant-a", reader: reader)
    end
    assert_empty reader.payers_calls
    assert_empty reader.status_calls
  end
end
