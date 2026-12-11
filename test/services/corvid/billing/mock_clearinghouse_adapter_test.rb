# frozen_string_literal: true

require "test_helper"

class Corvid::Billing::MockClearinghouseAdapterTest < ActiveSupport::TestCase
  setup do
    @adapter = Corvid::Billing::MockClearinghouseAdapter.new
  end

  test "register_claim validates status and amounts like ClaimStatusReport" do
    assert_raises(ArgumentError) { @adapter.register_claim("X", status: "submitted") }
    @adapter.register_claim("X", status: "accepted")
    report = @adapter.check_status("X")
    assert report.found?
    assert_equal "accepted", report.status
  end

  test "check_status returns not_found for unknown ids" do
    report = @adapter.check_status("CLM-UNKNOWN-001")
    assert report.not_found?
    refute report.found?
  end

  test "fail_with makes check_status raise" do
    @adapter.register_claim("CLM-FAIL-001", status: "accepted")
    @adapter.fail_with("CLM-FAIL-001", Timeout::Error)

    assert_raises(Timeout::Error) { @adapter.check_status("CLM-FAIL-001") }
  end

  test "checked records ids in order" do
    @adapter.check_status("A")
    @adapter.check_status("B")
    @adapter.check_status("A")
    assert_equal %w[A B A], @adapter.checked
  end

  test "submit_claim and fetch_remittance stay unimplemented" do
    assert_raises(NotImplementedError) { @adapter.submit_claim({}) }
    assert_raises(NotImplementedError) { @adapter.fetch_remittance }
  end
end
