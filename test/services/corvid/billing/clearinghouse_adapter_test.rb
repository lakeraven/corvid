# frozen_string_literal: true

require "test_helper"

class Corvid::Billing::ClearinghouseAdapterTest < ActiveSupport::TestCase
  setup do
    @adapter = Corvid::Billing::ClearinghouseAdapter.new
  end

  test "submit_claim raises NotImplementedError" do
    assert_raises(NotImplementedError) { @adapter.submit_claim({}) }
  end

  test "check_status raises NotImplementedError" do
    assert_raises(NotImplementedError) { @adapter.check_status("CLM-ADAPTER-001") }
  end

  test "fetch_remittance raises NotImplementedError" do
    assert_raises(NotImplementedError) { @adapter.fetch_remittance }
  end

  test "fetch_remittance with date_range raises NotImplementedError" do
    range = Date.new(2025, 1, 1)..Date.new(2025, 1, 31)
    assert_raises(NotImplementedError) { @adapter.fetch_remittance(date_range: range) }
  end
end
