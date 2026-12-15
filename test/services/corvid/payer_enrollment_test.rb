# frozen_string_literal: true

require "test_helper"

class Corvid::PayerEnrollmentTest < ActiveSupport::TestCase
  EXPECTED_STATUSES = %w[
    NOT_ENROLLED DRAFT PROVISIONING LIVE REJECTED PROVIDER_ACTION_REQUIRED UNKNOWN
  ].freeze

  EXPECTED_TRANSACTION_TYPES = %w[eligibility claim remittance].freeze

  # -- constants -------------------------------------------------------------

  test "STATUSES is frozen and matches contract" do
    assert_equal EXPECTED_STATUSES, Corvid::PayerEnrollment::STATUSES
    assert_predicate Corvid::PayerEnrollment::STATUSES, :frozen?
  end

  test "UNKNOWN and LIVE constants match STATUSES entries" do
    assert_equal "UNKNOWN", Corvid::PayerEnrollment::UNKNOWN
    assert_equal "LIVE", Corvid::PayerEnrollment::LIVE
    assert_includes Corvid::PayerEnrollment::STATUSES, Corvid::PayerEnrollment::UNKNOWN
    assert_includes Corvid::PayerEnrollment::STATUSES, Corvid::PayerEnrollment::LIVE
  end

  test "TRANSACTION_TYPES is frozen subset of BillingTransaction types" do
    types = Corvid::PayerEnrollment::TRANSACTION_TYPES
    assert_equal EXPECTED_TRANSACTION_TYPES, types
    assert_predicate types, :frozen?
    types.each do |type|
      assert_includes Corvid::BillingTransaction::TRANSACTION_TYPES, type
    end
  end

  # -- normalize_status ------------------------------------------------------

  test "normalize_status returns exact STATUSES strings unchanged" do
    Corvid::PayerEnrollment::STATUSES.each do |status|
      assert_equal status, Corvid::PayerEnrollment.normalize_status(status)
    end
  end

  test "normalize_status fail-closed for unrecognised values" do
    unknown_inputs = [
      nil, "", "live", " LIVE", :LIVE, "ENROLLED", true, 1, { enrolled: true }
    ]
    unknown_inputs.each do |input|
      assert_equal "UNKNOWN", Corvid::PayerEnrollment.normalize_status(input),
                   "expected UNKNOWN for #{input.inspect}"
    end
  end

  test "normalize_status returns frozen canonical STATUSES object for mutable caller strings" do
    Corvid::PayerEnrollment::STATUSES.each do |canonical|
      caller_string = +canonical
      refute_predicate caller_string, :frozen?

      result = Corvid::PayerEnrollment.normalize_status(caller_string)

      assert_predicate result, :frozen?, "expected frozen for #{canonical}"
      assert result.equal?(canonical), "expected STATUSES entry object for #{canonical}"
    end
  end

  test "normalize_status coerces String subclass to plain frozen UNKNOWN constant" do
    subclass = Class.new(String)
    value = subclass.new("UNKNOWN")
    result = Corvid::PayerEnrollment.normalize_status(value)

    assert_equal String, result.class
    assert result.equal?(Corvid::PayerEnrollment::UNKNOWN)
  end

  test "normalize_status does not trust is_a? on non-string status impersonators" do
    impostor = Object.new
    impostor.define_singleton_method(:is_a?) do |klass|
      klass == String ? true : super(klass)
    end
    impostor.define_singleton_method(:==) do |other|
      other == "NOT_ENROLLED"
    end
    impostor.define_singleton_method(:to_str) do
      "NOT_ENROLLED"
    end

    assert_equal "UNKNOWN", Corvid::PayerEnrollment.normalize_status(impostor)
    refute Corvid::PayerEnrollment.live?(impostor)
  end

  # -- live? -----------------------------------------------------------------

  test "live? is true only for exactly LIVE string" do
    assert Corvid::PayerEnrollment.live?("LIVE")
    refute Corvid::PayerEnrollment.live?("UNKNOWN")
    refute Corvid::PayerEnrollment.live?(nil)
    refute Corvid::PayerEnrollment.live?("live")
    refute Corvid::PayerEnrollment.live?(:LIVE)
    refute Corvid::PayerEnrollment.live?("PROVISIONING")
  end

  # -- NullPayerEnrollmentReader ---------------------------------------------

  test "NullPayerEnrollmentReader payers returns empty array" do
    reader = Corvid::NullPayerEnrollmentReader.new
    assert_equal [], reader.payers(tenant: "tenant-a")
  end

  test "NullPayerEnrollmentReader status returns UNKNOWN for every transaction type" do
    reader = Corvid::NullPayerEnrollmentReader.new
    Corvid::PayerEnrollment::TRANSACTION_TYPES.each do |transaction_type|
      status = reader.status(
        tenant: "tenant-a",
        payer: "Synthetic Payer North",
        transaction_type: transaction_type
      )
      assert_equal "UNKNOWN", status
      refute Corvid::PayerEnrollment.live?(status)
    end
  end

  # -- configuration ---------------------------------------------------------

  test "fresh Configuration defaults payer_enrollment_reader to nil" do
    config = Corvid::Configuration.new
    assert_nil config.payer_enrollment_reader
  end
end
