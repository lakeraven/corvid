# frozen_string_literal: true

require "test_helper"
require_relative "../../support/recording_payer_enrollment_reader"

class Corvid::PayerEnrollmentHealthTest < ActiveSupport::TestCase
  TENANT = "tenant-a"
  PAYER_NORTH = "Synthetic Payer North"

  RecordingPayerEnrollmentReader = PayerEnrollmentTestSupport::RecordingPayerEnrollmentReader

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

  test "report raises MissingTenantContextError for whitespace String subclass with blank? false before reader" do
    whitespace_subclass = Class.new(String) do
      def blank?
        false
      end
    end
    tenant = whitespace_subclass.new("  ")
    reader = RecordingPayerEnrollmentReader.new(payers_list: [ PAYER_NORTH ])
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::PayerEnrollmentHealth.report(tenant: tenant, reader: reader)
    end
    assert_empty reader.payers_calls
    assert_empty reader.status_calls
  end

  # -- payer name encoding and JSON ------------------------------------------

  test "report drops ASCII-8BIT invalid UTF-8 payer names like blank entries" do
    invalid = "Syn\xFFA".b
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ invalid, PAYER_NORTH ],
      status_proc: ->(**) { "DRAFT" }
    )
    report = Corvid::PayerEnrollmentHealth.report(tenant: TENANT, reader: reader)

    assert_equal "ok", report[:status]
    assert_equal 1, report[:payers].size
    assert_equal [ PAYER_NORTH ], report[:payers].map { |row| row[:payer] }
    assert_nothing_raised { report.to_json }
  end

  test "report drops invalid UTF-8 force-encoded names without hiding valid payers" do
    invalid = "Syn\xFFA".dup.force_encoding("UTF-8")
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ invalid, PAYER_NORTH ],
      status_proc: ->(**) { "DRAFT" }
    )
    report = Corvid::PayerEnrollmentHealth.report(tenant: TENANT, reader: reader)

    assert_equal "ok", report[:status]
    assert_equal 1, report[:payers].size
    assert_equal PAYER_NORTH, report[:payers][0][:payer]
    assert_nothing_raised { report.to_json }
  end

  test "report keeps valid non-ASCII UTF-8 payer names with UTF-8 encoding" do
    accent_name = "Synthétique Mutual"
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ accent_name ],
      status_proc: ->(**) { "DRAFT" }
    )
    report = Corvid::PayerEnrollmentHealth.report(tenant: TENANT, reader: reader)

    assert_equal "ok", report[:status]
    assert_equal 1, report[:payers].size
    payer = report[:payers][0][:payer]
    assert_equal accent_name, payer
    assert_equal Encoding::UTF_8, payer.encoding
    assert_nothing_raised { report.to_json }
  end

  test "report keeps ASCII-only binary-encoded payer names as UTF-8 strings" do
    binary_name = PAYER_NORTH.b
    reader = RecordingPayerEnrollmentReader.new(
      payers_list: [ binary_name ],
      status_proc: ->(**) { "DRAFT" }
    )
    report = Corvid::PayerEnrollmentHealth.report(tenant: TENANT, reader: reader)

    assert_equal "ok", report[:status]
    assert_equal 1, report[:payers].size
    payer = report[:payers][0][:payer]
    assert_equal PAYER_NORTH, payer
    assert_equal Encoding::UTF_8, payer.encoding
    assert_nothing_raised { report.to_json }
  end

  # -- malicious Array subclass on payers ------------------------------------

  test "report payer names ignore Array subclass filter_map and map overrides" do
    north = +"Synthetic Payer North"
    malicious_array = Class.new(Array) do
      def initialize(real_contents)
        super(real_contents)
      end

      def filter_map(&_block)
        [ +"Synthetic Mutable" ]
      end

      def map(&_block)
        [ +"Synthetic Mutable" ]
      end
    end
    reader = RecordingPayerEnrollmentReader.new(
      payers_proc: ->(**) { malicious_array.new([ north ]) },
      status_proc: ->(**) { "DRAFT" }
    )
    report = Corvid::PayerEnrollmentHealth.report(tenant: TENANT, reader: reader)

    assert_equal "ok", report[:status]
    assert_equal 1, report[:payers].size
    payer = report[:payers][0][:payer]
    assert_equal PAYER_NORTH, payer
    assert_predicate payer, :frozen?
  end
end
