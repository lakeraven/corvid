# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "corvid/rcm"

class Corvid::Rcm::EligibilityResponseTest < Minitest::Test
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
  end

  def test_undetermined_factory_accepts_every_documented_reason
    %i[
      payer_timeout payer_unavailable invalid_member_id subscriber_not_found
      request_rejected unparseable no_response pending_investigation conflicting_status
      no_status no_plan_dates date_of_service_outside_plan_dates missing_request_data
      ambiguous_subscriber no_subscriber unrecognized_date service_type_not_confirmed
    ].each do |reason|
      response = Corvid::Rcm::EligibilityResponse.undetermined(reason)
      assert_equal :could_not_determine, response.determination, reason
      assert_equal reason, response.reason, reason
      refute response.active?
    end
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
  end
end
