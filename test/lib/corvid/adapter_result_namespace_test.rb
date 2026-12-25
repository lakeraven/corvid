# frozen_string_literal: true

require "test_helper"

class Corvid::AdapterResultNamespaceTest < ActiveSupport::TestCase
  test "TRANSIENT_NETWORK_ERRORS is defined on AdapterResult and not on Corvid" do
    assert_nil defined?(Corvid::TRANSIENT_NETWORK_ERRORS)
    assert_equal "constant", defined?(Corvid::AdapterResult::TRANSIENT_NETWORK_ERRORS)
  end
end
