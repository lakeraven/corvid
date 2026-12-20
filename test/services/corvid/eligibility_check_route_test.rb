# frozen_string_literal: true

require "test_helper"

class Corvid::EligibilityCheckRouteTest < ActiveSupport::TestCase
  EXPECTED_PURPOSES = %i[
    front_desk
    referral_decision
    schedule_sweep
    monthly_reverification
    alternate_resource_refresh
    referral_created
  ].freeze

  test "PURPOSES lists the six known purposes and is frozen" do
    assert_equal EXPECTED_PURPOSES.sort, Corvid::EligibilityCheckRoute::PURPOSES.sort
    assert_predicate Corvid::EligibilityCheckRoute::PURPOSES, :frozen?
    assert_equal 6, Corvid::EligibilityCheckRoute::PURPOSES.size
  end

  test "classify front_desk is interactive" do
    result = classify(:front_desk)

    assert_classification result, expected_route: :interactive, purpose: :front_desk
  end

  test "classify referral_decision is interactive" do
    result = classify(:referral_decision)

    assert_classification result, expected_route: :interactive, purpose: :referral_decision
  end

  test "classify schedule_sweep is scheduled" do
    result = classify(:schedule_sweep)

    assert_classification result, expected_route: :scheduled, purpose: :schedule_sweep
  end

  test "classify monthly_reverification is scheduled" do
    result = classify(:monthly_reverification)

    assert_classification result, expected_route: :scheduled, purpose: :monthly_reverification
  end

  test "classify alternate_resource_refresh is scheduled" do
    result = classify(:alternate_resource_refresh)

    assert_classification result, expected_route: :scheduled, purpose: :alternate_resource_refresh
  end

  test "classify referral_created with gates_active_decision true is interactive" do
    result = classify(:referral_created, gates_active_decision: true)

    assert_classification result, expected_route: :interactive, purpose: :referral_created
  end

  test "classify referral_created with gates_active_decision false is scheduled" do
    result = classify(:referral_created, gates_active_decision: false)

    assert_classification result, expected_route: :scheduled, purpose: :referral_created
  end

  test "classify referral_created without gates_active_decision raises ArgumentError" do
    assert_raises(ArgumentError) do
      Corvid::EligibilityCheckRoute.classify(purpose: :referral_created)
    end
  end

  test "classify referral_created with explicit gates_active_decision nil raises ArgumentError" do
    assert_raises(ArgumentError) do
      classify(:referral_created, gates_active_decision: nil)
    end
  end

  test "classify referral_created rejects non-boolean gates_active_decision" do
    assert_raises(ArgumentError) do
      classify(:referral_created, gates_active_decision: "yes")
    end
    assert_raises(ArgumentError) do
      classify(:referral_created, gates_active_decision: 1)
    end
  end

  test "classify normalises string purpose to symbol" do
    result = classify("front_desk")

    assert_equal :front_desk, result.purpose
    assert_predicate result, :interactive?
  end

  test "classify raises ArgumentError for unknown purpose" do
    assert_raises(ArgumentError) { classify(:urgent_desk) }
  end

  test "classify unknown purpose error message does not echo caller input" do
    token = "zz_unknown_token_zz"

    error = assert_raises(ArgumentError) { classify(token) }

    refute_includes error.message, token
  end

  test "classify raises ArgumentError for nil purpose" do
    assert_raises(ArgumentError) { classify(nil) }
  end

  test "classify raises ArgumentError for blank purpose" do
    assert_raises(ArgumentError) { classify("") }
    assert_raises(ArgumentError) { classify("   ") }
  end

  test "classify raises ArgumentError when purpose is not a String or Symbol" do
    assert_raises(ArgumentError) { classify(7) }
    assert_raises(ArgumentError) { classify(Object.new) }
  end

  test "classify ignores nil gates_active_decision for non-referral purposes" do
    assert_nothing_raised { classify(:front_desk, gates_active_decision: nil) }
    assert_nothing_raised { classify(:schedule_sweep, gates_active_decision: nil) }
  end

  test "classify raises ArgumentError when gates_active_decision is passed for other purposes" do
    assert_raises(ArgumentError) { classify(:front_desk, gates_active_decision: true) }
    assert_raises(ArgumentError) { classify(:front_desk, gates_active_decision: false) }
    assert_raises(ArgumentError) { classify(:monthly_reverification, gates_active_decision: false) }
    assert_raises(ArgumentError) { classify(:referral_decision, gates_active_decision: true) }
    assert_raises(ArgumentError) { classify(:schedule_sweep, gates_active_decision: true) }
    assert_raises(ArgumentError) { classify(:schedule_sweep, gates_active_decision: false) }
    assert_raises(ArgumentError) { classify(:alternate_resource_refresh, gates_active_decision: true) }
    assert_raises(ArgumentError) { classify(:alternate_resource_refresh, gates_active_decision: false) }
  end

  test "Classification value object is frozen with non-empty reason" do
    result = classify(:schedule_sweep)

    assert_predicate result, :frozen?
    assert_kind_of Corvid::EligibilityCheckRoute::Classification, result
    assert_predicate result.reason, :present?
    assert_predicate result, :scheduled?
    refute_predicate result, :interactive?
  end

  test "interactive Classification value object is frozen" do
    result = classify(:front_desk)

    assert_predicate result, :frozen?
    assert_predicate result, :interactive?
  end

  private

  def classify(purpose, gates_active_decision: nil)
    Corvid::EligibilityCheckRoute.classify(purpose: purpose, gates_active_decision: gates_active_decision)
  end

  def assert_classification(result, expected_route:, purpose:)
    assert_equal expected_route, result.route
    assert_equal purpose, result.purpose
    assert_predicate result.reason, :present?

    if expected_route == :interactive
      assert_predicate result, :interactive?
      refute_predicate result, :scheduled?
    else
      assert_predicate result, :scheduled?
      refute_predicate result, :interactive?
    end
  end
end
