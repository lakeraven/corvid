# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "corvid/rcm"

class Corvid::Rcm::EligibilityResponseTest < Minitest::Test
  NEW_UNDETERMINED_REASONS = %i[
    service_type_not_listed
    open_ended_coverage
    coverage_level_not_individual
    spend_down
    provider_restricted
  ].freeze

  def test_undetermined_factory_never_exposes_active_coverage
    response = Corvid::Rcm::EligibilityResponse.undetermined(:payer_timeout)

    assert_nil response.active
    refute response.active?
    assert_equal :could_not_determine, response.determination
    assert_equal :payer_timeout, response.reason

    assert_nil response.copay
    assert_nil response.deductible
    assert_nil response.coinsurance
    assert_nil response.oop_max
    assert_nil response.plan_name
    assert_nil response.member_identifier
    assert_nil response.missing_service_type
  end

  def test_undetermined_factory_accepts_every_documented_reason
    %i[
      payer_timeout payer_unavailable invalid_member_id subscriber_not_found
      request_rejected unparseable no_response pending_investigation conflicting_status
      no_status no_plan_dates date_of_service_outside_plan_dates missing_request_data
      ambiguous_subscriber no_subscriber unrecognized_date service_type_not_confirmed
      service_type_not_listed open_ended_coverage coverage_level_not_individual
      spend_down provider_restricted
    ].each do |reason|
      response = Corvid::Rcm::EligibilityResponse.undetermined(reason)
      assert_equal :could_not_determine, response.determination, reason
      assert_equal reason, response.reason, reason
      refute response.active?
      assert_nil response.missing_service_type
    end
  end

  def test_service_type_not_listed_undetermined_carries_no_amounts
    response = Corvid::Rcm::EligibilityResponse.undetermined(:service_type_not_listed)

    assert_nil response.copay
    assert_nil response.deductible
    assert_nil response.coinsurance
    assert_nil response.oop_max
    assert_equal({}, response.service_type_details)
    assert_equal([], response.benefits)
  end

  def test_each_new_reason_undetermined_carries_no_amounts
    NEW_UNDETERMINED_REASONS.each do |reason|
      response = Corvid::Rcm::EligibilityResponse.undetermined(reason)
      assert_nil response.copay, reason
      assert_nil response.deductible, reason
      assert_equal({}, response.service_type_details, reason)
      assert_equal([], response.benefits, reason)
    end
  end

  def test_service_type_not_listed_requires_missing_service_type
    error = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(
        active: nil,
        determination: :could_not_determine,
        reason: :service_type_not_listed
      )
    end
    assert_match(/missing_service_type/i, error.message)
  end

  def test_service_type_not_listed_accepts_missing_service_type
    response = Corvid::Rcm::EligibilityResponse.new(
      active: nil,
      determination: :could_not_determine,
      reason: :service_type_not_listed,
      missing_service_type: "98"
    )

    assert_equal "98", response.missing_service_type
    assert_nil response.copay
  end

  def test_missing_service_type_rejected_for_other_reasons
    error = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(
        active: nil,
        determination: :could_not_determine,
        reason: :no_plan_dates,
        missing_service_type: "98"
      )
    end
    refute_match(/unknown keyword/i, error.message)
    assert_match(/missing_service_type/i, error.message)
  end

  def test_determined_active_is_only_true_when_active_equals_true
    response = Corvid::Rcm::EligibilityResponse.new(
      active: true,
      determination: :determined,
      reason: nil
    )

    assert response.active?
    assert_equal true, response.active
    assert_nil response.reason
    assert_nil response.missing_service_type
  end
end
