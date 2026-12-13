# frozen_string_literal: true

require "test_helper"

# corvid#408 (slice 1): TTL for persisted 271 eligibility responses.
class Corvid::ConfigurationEligibilityResponseTtlTest < ActiveSupport::TestCase
  setup do
    Corvid.reset_configuration!
  end

  teardown do
    Corvid.reset_configuration!
  end

  test "eligibility_response_ttl defaults to 24 hours" do
    ttl = Corvid.configuration.eligibility_response_ttl

    assert_kind_of ActiveSupport::Duration, ttl
    assert_equal 24.hours, ttl
  end

  test "eligibility_response_ttl accepts a positive ActiveSupport::Duration" do
    Corvid.configure { |c| c.eligibility_response_ttl = 6.hours }

    assert_equal 6.hours, Corvid.configuration.eligibility_response_ttl
  end

  test "eligibility_response_ttl rejects a bare Integer seconds value" do
    assert_raises(ArgumentError) do
      Corvid.configure { |c| c.eligibility_response_ttl = 3600 }
    end
  end

  test "eligibility_response_ttl rejects nil" do
    assert_raises(ArgumentError) do
      Corvid.configure { |c| c.eligibility_response_ttl = nil }
    end
  end

  test "eligibility_response_ttl rejects a String duration" do
    assert_raises(ArgumentError) do
      Corvid.configure { |c| c.eligibility_response_ttl = "24 hours" }
    end
  end

  test "eligibility_response_ttl rejects zero duration" do
    assert_raises(ArgumentError) do
      Corvid.configure { |c| c.eligibility_response_ttl = 0.days }
    end
  end

  test "eligibility_response_ttl rejects negative duration" do
    assert_raises(ArgumentError) do
      Corvid.configure { |c| c.eligibility_response_ttl = (-1).hour }
    end
  end

  test "eligibility_response_ttl resets to default when configuration is reset" do
    Corvid.configure { |c| c.eligibility_response_ttl = 2.days }
    Corvid.reset_configuration!

    assert_equal 24.hours, Corvid.configuration.eligibility_response_ttl
  end
end
