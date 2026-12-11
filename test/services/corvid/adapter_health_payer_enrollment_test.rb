# frozen_string_literal: true

require "test_helper"

class Corvid::AdapterHealthPayerEnrollmentTest < ActiveSupport::TestCase
  TENANT = "tenant-a"
  OTHER_TENANT = "tenant-b"
  AMBIENT_TENANT = "tenant-ambient"

  PAYER_NORTH = "Synthetic Payer North"
  PAYER_EXAMPLE = "Example Health Plan"

  FROZEN_NOW = Time.zone.parse("2025-06-15 12:00:00 UTC")
  SYNTH_ENROLL_SECRET = "SYNTH-ENROLL-SECRET"

  setup do
    @saved_edi_adapter = Corvid.configuration.edi_adapter
    if Corvid.configuration.respond_to?(:payer_enrollment_reader)
      @saved_payer_enrollment_reader = Corvid.configuration.payer_enrollment_reader
      Corvid.configuration.payer_enrollment_reader = nil
    end
    Corvid.configuration.edi_adapter = nil
    Corvid::TenantContext.reset!
  end

  teardown do
    Corvid.configuration.edi_adapter = @saved_edi_adapter
    if Corvid.configuration.respond_to?(:payer_enrollment_reader) && defined?(@saved_payer_enrollment_reader)
      Corvid.configuration.payer_enrollment_reader = @saved_payer_enrollment_reader
    end
    Corvid::TenantContext.reset!
  end

  # -- shape -----------------------------------------------------------------

  test "payer_enrollment block has exactly status and payers keys" do
    result = connection_health(tenant: TENANT)
    block = result[:payer_enrollment]
    assert_equal %i[status payers].sort, block.keys.sort
  end

  test "payer_enrollment status is one of not_configured ok error" do
    result = connection_health(tenant: TENANT)
    assert_includes %w[not_configured ok error], result[:payer_enrollment][:status]
  end

  test "payer_enrollment payers entries have payer and enrollments with contract keys" do
    Corvid.configuration.payer_enrollment_reader = two_payer_recording_reader
    result = connection_health(tenant: TENANT)
    result[:payer_enrollment][:payers].each do |entry|
      assert_equal %i[payer enrollments].sort, entry.keys.sort
      assert entry[:payer].is_a?(String)
      assert_equal Corvid::PayerEnrollment::TRANSACTION_TYPES.sort, entry[:enrollments].keys.sort
      entry[:enrollments].each_value do |status|
        assert_includes Corvid::PayerEnrollment::STATUSES, status
      end
    end
  end

  # -- case a: not configured ------------------------------------------------

  test "payer_enrollment not_configured when reader is nil" do
    Corvid.configuration.payer_enrollment_reader = nil
    result = connection_health(tenant: TENANT)
    assert_equal({ status: "not_configured", payers: [] }, result[:payer_enrollment])
  end

  # -- case b: configured reader with two payers -----------------------------

  test "payer_enrollment ok reflects reader payers and statuses in order" do
    reader = two_payer_recording_reader
    Corvid.configuration.payer_enrollment_reader = reader
    result = connection_health(tenant: TENANT)
    enrollment = result[:payer_enrollment]

    assert_equal "ok", enrollment[:status]
    assert_equal 2, enrollment[:payers].size
    assert_equal PAYER_NORTH, enrollment[:payers][0][:payer]
    assert_equal(
      {
        "eligibility" => "LIVE",
        "claim" => "PROVISIONING",
        "remittance" => "NOT_ENROLLED"
      },
      enrollment[:payers][0][:enrollments]
    )
    assert_equal PAYER_EXAMPLE, enrollment[:payers][1][:payer]
    assert_equal(
      {
        "eligibility" => "LIVE",
        "claim" => "UNKNOWN",
        "remittance" => "REJECTED"
      },
      enrollment[:payers][1][:enrollments]
    )
  end

  # -- case c: tenant and transaction_type forwarded -------------------------

  test "payer_enrollment passes tenant to reader without ambient tenant context" do
    reader = two_payer_recording_reader
    Corvid.configuration.payer_enrollment_reader = reader
    assert_nil Corvid::TenantContext.current_tenant_identifier

    connection_health(tenant: TENANT)

    assert_equal [ { tenant: TENANT } ], reader.payers_calls

    assert_equal 6, reader.status_calls.size
    expected_pairs = [ PAYER_NORTH, PAYER_EXAMPLE ].product(Corvid::PayerEnrollment::TRANSACTION_TYPES)
    actual_pairs = reader.status_calls.map { |call| [ call[:payer], call[:transaction_type] ] }
    assert_equal expected_pairs.sort, actual_pairs.sort
    reader.status_calls.each do |call|
      assert_equal TENANT, call[:tenant]
    end
  end

  # -- case d: unrecognised status values become UNKNOWN ---------------------

  test "payer_enrollment normalises unrecognised reader status values to UNKNOWN" do
    [ "live", nil, :LIVE, "ENROLLED", 1 ].each do |bad_value|
      Corvid.configuration.payer_enrollment_reader = RecordingPayerEnrollmentReader.new(
        payers_list: [ PAYER_NORTH ],
        status_proc: ->(**) { bad_value }
      )
      enrollments = connection_health(tenant: TENANT).dig(:payer_enrollment, :payers, 0, :enrollments)

      enrollments.each_value do |status|
        assert_equal "UNKNOWN", status, "bad input #{bad_value.inspect} must not become #{status}"
        refute_equal "LIVE", status
      end
    end
  end

  # -- case e: status raises for one cell ------------------------------------

  test "payer_enrollment status cell error becomes UNKNOWN without leaking message" do
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ PAYER_NORTH ],
      status_proc: lambda { |transaction_type:, **|
        raise StandardError, SYNTH_ENROLL_SECRET if transaction_type == "claim"

        "LIVE"
      }
    )
    Corvid.configuration.payer_enrollment_reader = reader
    result = connection_health(tenant: TENANT)
    enrollment = result[:payer_enrollment]

    assert_equal "ok", enrollment[:status]
    enrollments = enrollment[:payers][0][:enrollments]
    assert_equal "LIVE", enrollments["eligibility"]
    assert_equal "UNKNOWN", enrollments["claim"]
    assert_equal "LIVE", enrollments["remittance"]
    refute_includes result.inspect, SYNTH_ENROLL_SECRET
  end

  # -- case f: payers raises -------------------------------------------------

  test "payer_enrollment payers error yields error status and preserves connections" do
    baseline = connection_health(tenant: TENANT)
    reader = RecordingPayerEnrollmentReader.new(
      payers_proc: ->(**) { raise StandardError, SYNTH_ENROLL_SECRET }
    )
    Corvid.configuration.payer_enrollment_reader = reader
    result = connection_health(tenant: TENANT)

    assert_equal({ status: "error", payers: [] }, result[:payer_enrollment])
    refute_includes result.inspect, SYNTH_ENROLL_SECRET
    assert_equal baseline[:connections], result[:connections]
    assert_equal baseline[:edi_adapter], result[:edi_adapter]
  end

  test "payer_enrollment payers NotImplementedError yields error status and preserves connections" do
    baseline = connection_health(tenant: TENANT)
    reader = RecordingPayerEnrollmentReader.new(
      payers_proc: ->(**) { raise NotImplementedError }
    )
    Corvid.configuration.payer_enrollment_reader = reader
    result = connection_health(tenant: TENANT)

    assert_equal({ status: "error", payers: [] }, result[:payer_enrollment])
    assert_equal baseline[:connections], result[:connections]
    assert_equal baseline[:edi_adapter], result[:edi_adapter]
  end

  test "payer_enrollment status NotImplementedError for one cell becomes UNKNOWN" do
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ PAYER_NORTH ],
      status_proc: lambda { |transaction_type:, **|
        raise NotImplementedError if transaction_type == "claim"

        "LIVE"
      }
    )
    Corvid.configuration.payer_enrollment_reader = reader
    enrollment = connection_health(tenant: TENANT)[:payer_enrollment]

    assert_equal "ok", enrollment[:status]
    enrollments = enrollment[:payers][0][:enrollments]
    assert_equal "LIVE", enrollments["eligibility"]
    assert_equal "UNKNOWN", enrollments["claim"]
    assert_equal "LIVE", enrollments["remittance"]
  end

  test "payer_enrollment report cell statuses survive reader buffer mutation after return" do
    buffer = +"NOT_ENROLLED"
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ PAYER_NORTH, PAYER_EXAMPLE ],
      status_proc: ->(**) { buffer }
    )
    Corvid.configuration.payer_enrollment_reader = reader
    result = connection_health(tenant: TENANT)
    buffer.replace("LIVE")

    result[:payer_enrollment][:payers].each do |entry|
      entry[:enrollments].each_value do |status|
        assert_equal "NOT_ENROLLED", status
      end
    end
  end

  test "payer_enrollment gives the reader a frozen tenant copy it cannot mutate" do
    tenant_arg = +"tenant-a"
    reader = TenantMutatingPayerEnrollmentReader.new(payers_list: [ PAYER_NORTH ])
    Corvid.configuration.payer_enrollment_reader = reader
    result = connection_health(tenant: tenant_arg)

    assert_equal "tenant-a", result[:tenant]
    assert_equal "tenant-a", tenant_arg
    refute_predicate tenant_arg, :frozen?
    assert_predicate reader.received_tenant, :frozen?
    assert_equal "tenant-a", reader.received_tenant
    refute_empty reader.status_calls
    reader.status_calls.each do |call|
      assert_equal "tenant-a", call[:tenant]
    end
  end

  # -- case g: payers non-array ----------------------------------------------

  [ nil, "not-an-array", { payer: PAYER_NORTH } ].each do |bad_payers|
    test "payer_enrollment payers returning #{bad_payers.inspect} yields error status" do
      reader = RecordingPayerEnrollmentReader.new(payers_list: bad_payers)
      Corvid.configuration.payer_enrollment_reader = reader
      enrollment = connection_health(tenant: TENANT)[:payer_enrollment]
      assert_equal "error", enrollment[:status]
      assert_equal [], enrollment[:payers]
    end
  end

  # -- case h: invalid payer entries filtered and deduplicated ---------------

  test "payer_enrollment drops blank non-string payers and deduplicates" do
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ nil, "", "  ", 42, PAYER_NORTH, PAYER_NORTH, PAYER_EXAMPLE ],
      status_proc: ->(**) { "DRAFT" }
    )
    Corvid.configuration.payer_enrollment_reader = reader
    payers = connection_health(tenant: TENANT).dig(:payer_enrollment, :payers)

    assert_equal [ PAYER_NORTH, PAYER_EXAMPLE ], payers.map { |entry| entry[:payer] }
  end

  # -- case i: tenant guards before reader -----------------------------------

  test "payer_enrollment tenant guards run before reader with nil tenant" do
    reader = RecordingPayerEnrollmentReader.new(payers_list: [ PAYER_NORTH ])
    Corvid.configuration.payer_enrollment_reader = reader
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT

    assert_raises(Corvid::MissingTenantContextError) { connection_health(tenant: nil) }
    assert_empty reader.payers_calls
    assert_empty reader.status_calls
  end

  test "payer_enrollment tenant guards run before reader on cross-tenant mismatch" do
    reader = RecordingPayerEnrollmentReader.new(payers_list: [ PAYER_NORTH ])
    Corvid.configuration.payer_enrollment_reader = reader
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT

    assert_raises(Corvid::CrossTenantAccessError) { connection_health(tenant: TENANT) }
    assert_empty reader.payers_calls
    assert_empty reader.status_calls
  end

  test "payer_enrollment tenant guards run before reader on non-string tenant" do
    reader = RecordingPayerEnrollmentReader.new(payers_list: [ PAYER_NORTH ])
    Corvid.configuration.payer_enrollment_reader = reader

    assert_raises(ArgumentError) { connection_health(tenant: :"tenant-a") }
    assert_empty reader.payers_calls
    assert_empty reader.status_calls
  end

  # -- case j: NullPayerEnrollmentReader explicit ----------------------------

  test "payer_enrollment with NullPayerEnrollmentReader is not_configured never LIVE" do
    Corvid.configuration.payer_enrollment_reader = Corvid::NullPayerEnrollmentReader.new
    enrollment = connection_health(tenant: TENANT)[:payer_enrollment]

    assert_equal({ status: "not_configured", payers: [] }, enrollment)
    refute_includes enrollment.inspect, "LIVE"
  end

  test "payer_enrollment ok with empty payers when reader returns empty array" do
    Corvid.configuration.payer_enrollment_reader = RecordingPayerEnrollmentReader.new(payers_list: [])
    enrollment = connection_health(tenant: TENANT)[:payer_enrollment]

    assert_equal({ status: "ok", payers: [] }, enrollment)
  end

  # -- round 2: immutable payer names in report ------------------------------

  test "payer_enrollment report payer name survives reader buffer mutation after return" do
    buffer = +PAYER_NORTH
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ buffer ],
      status_proc: ->(**) { "LIVE" }
    )
    Corvid.configuration.payer_enrollment_reader = reader
    result = connection_health(tenant: TENANT)
    buffer.replace(PAYER_EXAMPLE)

    held = result[:payer_enrollment][:payers][0][:payer]
    assert_equal PAYER_NORTH, held
    assert_predicate held, :frozen?
    refute held.equal?(buffer)
  end

  test "payer_enrollment freezes payer names passed to reader status" do
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ +PAYER_NORTH, +PAYER_EXAMPLE ],
      status_proc: lambda { |payer:, **|
        intended = payer.dup
        begin
          payer.replace(PAYER_EXAMPLE)
        rescue FrozenError
          nil
        end
        intended == PAYER_NORTH ? "LIVE" : "REJECTED"
      }
    )
    Corvid.configuration.payer_enrollment_reader = reader
    enrollment = connection_health(tenant: TENANT)[:payer_enrollment]

    assert_equal "ok", enrollment[:status]
    assert_equal 2, enrollment[:payers].size
    assert_equal PAYER_NORTH, enrollment[:payers][0][:payer]
    enrollment[:payers][0][:enrollments].each_value { |status| assert_equal "LIVE", status }
    assert_equal PAYER_EXAMPLE, enrollment[:payers][1][:payer]
    enrollment[:payers][1][:enrollments].each_value { |status| assert_equal "REJECTED", status }

    reader.status_calls.each do |call|
      assert_predicate call[:payer], :frozen?, "status must receive a frozen payer copy"
    end
  end

  test "payer_enrollment coerces payer String subclass to plain String in report" do
    subclass = Class.new(String)
    payer_name = subclass.new(PAYER_NORTH)
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ payer_name ],
      status_proc: ->(**) { "LIVE" }
    )
    Corvid.configuration.payer_enrollment_reader = reader
    payer = connection_health(tenant: TENANT).dig(:payer_enrollment, :payers, 0, :payer)

    assert_equal String, payer.class
    assert_equal PAYER_NORTH, payer
  end

  private

  def connection_health(tenant:)
    Corvid::AdapterHealthService.connection_health(tenant: tenant)
  end

  def two_payer_recording_reader
    RecordingPayerEnrollmentReader.new(
      payers_list: [ PAYER_NORTH, PAYER_EXAMPLE ],
      status_proc: lambda { |payer:, transaction_type:, **|
        matrix = {
          PAYER_NORTH => {
            "eligibility" => "LIVE",
            "claim" => "PROVISIONING",
            "remittance" => "NOT_ENROLLED"
          },
          PAYER_EXAMPLE => {
            "eligibility" => "LIVE",
            "claim" => "UNKNOWN",
            "remittance" => "REJECTED"
          }
        }
        matrix.fetch(payer).fetch(transaction_type)
      }
    )
  end

  class RecordingPayerEnrollmentReader
    attr_reader :payers_calls, :status_calls

    def initialize(payers_list: nil, payers_proc: nil, status_proc: nil)
      @payers_list = payers_list
      @payers_proc = payers_proc
      @status_proc = status_proc
      @payers_calls = []
      @status_calls = []
    end

    def payers(tenant:)
      @payers_calls << { tenant: tenant }
      if @payers_proc
        @payers_proc.call(tenant: tenant)
      else
        @payers_list
      end
    end

    def status(tenant:, payer:, transaction_type:)
      @status_calls << { tenant: tenant, payer: payer, transaction_type: transaction_type }
      if @status_proc
        @status_proc.call(tenant: tenant, payer: payer, transaction_type: transaction_type)
      else
        "UNKNOWN"
      end
    end
  end

  class TenantMutatingPayerEnrollmentReader < RecordingPayerEnrollmentReader
    attr_reader :received_tenant

    def payers(tenant:)
      @received_tenant = tenant
      begin
        tenant.replace("tenant-b")
      rescue FrozenError
        nil
      end
      super
    end
  end
end
