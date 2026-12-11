# frozen_string_literal: true

require "test_helper"

# corvid#118: update_columns touch: key bypasses guarded lifecycle columns.
class Corvid::SocialCareReferralRound4Test < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  TENANT = "tnt_118"
  FACILITY = "fac_118"
  RESOURCE = "res_118_x"
  T0 = Time.utc(2026, 6, 10, 14, 0, 0)

  def assert_refused
    result = nil
    raised = false
    begin
      result = yield
    rescue ActiveRecord::ActiveRecordError
      raised = true
    end
    assert raised || result == false,
           "expected refusal (false or ActiveRecord::ActiveRecordError), got #{result.inspect}"
  end

  def create_referral(patient:)
    Corvid::SocialCareReferral.create!(facility_identifier: FACILITY, patient_identifier: patient)
  end

  def housing_need_identified!(patient:)
    referral = create_referral(patient: patient)
    assert referral.identify_need!("housing"), referral.errors.full_messages.inspect
    referral.reload
  end

  def routed_housing!(patient:)
    referral = housing_need_identified!(patient: patient)
    travel_to(T0) { assert referral.route!(RESOURCE), referral.errors.full_messages.inspect }
    referral.reload
  end

  def outcome_recorded_housing!(patient:)
    referral = routed_housing!(patient: patient)
    travel_to(T0 + 1.day) do
      assert referral.record_outcome!(connection: "connected", need: "met"),
             referral.errors.full_messages.inspect
    end
    referral.reload
  end

  # -- 1. routed referral: update_columns(touch: ...) bypass -----------------

  test "update_columns touch routed_at on routed referral is refused and leaves routed_at at T0" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_r4_uc_touch_routed_at")
      updated_before = referral.updated_at

      assert_refused { referral.update_columns(touch: :routed_at) }

      referral.reload
      assert_equal T0, referral.routed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  test "update_columns touch true on routed referral is refused and leaves updated_at unchanged" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_r4_uc_touch_true")
      updated_before = referral.updated_at

      assert_refused { referral.update_columns(touch: true) }

      referral.reload
      assert_equal T0, referral.routed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  test "update_columns string touch key for routed_at on routed referral is refused" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_r4_uc_touch_str_key")
      updated_before = referral.updated_at

      assert_refused { referral.update_columns("touch" => :routed_at) }

      referral.reload
      assert_equal T0, referral.routed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  # -- 2. outcome-recorded referral ------------------------------------------

  test "update_columns touch outcome_recorded_at on outcome_recorded referral is refused" do
    with_tenant(TENANT) do
      referral = outcome_recorded_housing!(patient: "pt_118_r4_uc_touch_outcome")
      outcome_at = referral.outcome_recorded_at

      assert_refused { referral.update_columns(touch: :outcome_recorded_at) }

      referral.reload
      assert_equal outcome_at, referral.outcome_recorded_at
    end
  end

  # -- 3. closed referral ----------------------------------------------------

  test "update_columns touch closed_at on closed referral is refused" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_r4_uc_touch_closed_at")
      travel_to(T0) { assert referral.close!("patient_declined") }
      referral.reload

      closed_before = referral.closed_at
      updated_before = referral.updated_at

      assert_refused { referral.update_columns(touch: :closed_at) }

      referral.reload
      assert_equal closed_before, referral.closed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  test "update_columns non-guarded column on closed referral is refused" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_r4_uc_closed_plain")
      travel_to(T0) { assert referral.close!("patient_declined") }
      referral.reload

      closed_before = referral.closed_at
      updated_before = referral.updated_at
      tamper_at = T0 + 5.hours

      assert_refused { referral.update_columns(updated_at: tamper_at) }

      referral.reload
      assert_equal closed_before, referral.closed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  # -- 4. open referral: non-guarded columns remain writable -----------------

  test "update_columns updated_at on open need_identified referral still succeeds" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_r4_uc_open_updated_at")
      new_updated_at = T0 + 1.hour

      travel_to(new_updated_at) do
        assert referral.update_columns(updated_at: new_updated_at)
      end

      referral.reload
      assert_equal new_updated_at, referral.updated_at
    end
  end

  test "update_column on a non-guarded column of an open referral still succeeds" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_r4_ucol_open")
      new_updated_at = T0 + 2.hours

      assert referral.update_column(:updated_at, new_updated_at)

      referral.reload
      assert_equal new_updated_at, referral.updated_at
    end
  end

  test "update_column with a truthy touch is refused on a routed referral" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_r4_ucol_touch")
      updated_before = referral.updated_at

      assert_refused { referral.update_column(:updated_at, T0 + 3.hours, touch: true) }

      referral.reload
      assert_equal T0, referral.routed_at
      assert_equal updated_before, referral.updated_at
    end
  end
end
