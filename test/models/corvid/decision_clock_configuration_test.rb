# frozen_string_literal: true

require "test_helper"

module Corvid
  class DecisionClockConfigurationTest < ActiveSupport::TestCase
    teardown do
      Corvid.reset_configuration!
    end

    test "decision_time_days defaults to empty" do
      assert_equal({}, Corvid.configuration.decision_time_days)
    end

    test "facility_time_zones defaults to empty" do
      assert_equal({}, Corvid.configuration.facility_time_zones)
    end

    test "decision_time_days accepts tenant program map with symbol keys stringified" do
      Corvid.configuration.decision_time_days = { tnt_cfg: { prc: 14 } }
      assert_equal({ "tnt_cfg" => { "prc" => 14 } }, Corvid.configuration.decision_time_days)
    end

    test "facility_time_zones accepts symbol keys stringified" do
      Corvid.configuration.facility_time_zones = { tnt_cfg: { fac_a: "America/Denver" } }
      assert_equal({ "tnt_cfg" => { "fac_a" => "America/Denver" } },
        Corvid.configuration.facility_time_zones)
    end

    test "decision_time_days rejects non-Hash" do
      assert_raises(ArgumentError) { Corvid.configuration.decision_time_days = 14 }
    end

    test "decision_time_days rejects non-positive days" do
      assert_raises(ArgumentError) do
        Corvid.configuration.decision_time_days = { "tnt" => { "prc" => 0 } }
      end
    end

    test "decision_time_days rejects non-Integer days" do
      assert_raises(ArgumentError) do
        Corvid.configuration.decision_time_days = { "tnt" => { "prc" => 14.5 } }
      end
    end

    test "facility_time_zones rejects non-Hash" do
      assert_raises(ArgumentError) { Corvid.configuration.facility_time_zones = "America/Denver" }
    end

    test "facility_time_zones rejects unknown zone name" do
      assert_raises(ArgumentError) do
        Corvid.configuration.facility_time_zones = { "tnt" => { "fac" => "Not/A_Zone" } }
      end
    end

    test "reset_configuration! clears decision clock configuration" do
      Corvid.configuration.decision_time_days = { "tnt" => { "prc" => 7 } }
      Corvid.configuration.facility_time_zones = { "tnt" => { "fac" => "America/Denver" } }
      Corvid.reset_configuration!
      assert_equal({}, Corvid.configuration.decision_time_days)
      assert_equal({}, Corvid.configuration.facility_time_zones)
    end
  end
end
