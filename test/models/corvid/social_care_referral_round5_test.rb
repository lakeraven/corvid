# frozen_string_literal: true

require "test_helper"

# corvid#118 round 5: attribute_in_database status blind spots and increment! touch bypass.
class Corvid::SocialCareReferralRound5Test < ActiveSupport::TestCase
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

  def closed_housing!(patient:)
    referral = routed_housing!(patient: patient)
    travel_to(T0) { assert referral.close!("patient_declined") }
    referral.reload
  end

  # -- A. Partially loaded row: status absent from in-memory snapshot --------

  test "partially loaded closed referral refuses update_columns and leaves row unchanged" do
    with_tenant(TENANT) do
      referral = closed_housing!(patient: "pt_118_r5_a_partial_uc")
      closed_before = referral.closed_at
      updated_before = referral.updated_at
      partial = Corvid::SocialCareReferral.select(:id, :tenant_identifier).find(referral.id)
      tamper_at = T0 + 3.days

      travel_to(tamper_at) do
        assert_refused { partial.update_columns(updated_at: tamper_at) }
      end

      referral.reload
      assert_equal closed_before, referral.closed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  test "partially loaded closed referral refuses touch and leaves row unchanged" do
    with_tenant(TENANT) do
      referral = closed_housing!(patient: "pt_118_r5_a_partial_touch")
      closed_before = referral.closed_at
      updated_before = referral.updated_at
      partial = Corvid::SocialCareReferral.select(:id, :tenant_identifier).find(referral.id)
      tamper_at = T0 + 3.days

      travel_to(tamper_at) do
        assert_refused { partial.touch }
      end

      referral.reload
      assert_equal closed_before, referral.closed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  # -- B. Stale instance: DB closed while snapshot still shows routed --------

  test "stale routed instance refuses update_columns after another instance closes" do
    with_tenant(TENANT) do
      stale = housing_need_identified!(patient: "pt_118_r5_b_stale_uc")
      travel_to(T0) { assert stale.route!(RESOURCE), stale.errors.full_messages.inspect }

      authoritative = Corvid::SocialCareReferral.find(stale.id)
      travel_to(T0) { assert authoritative.close!("patient_declined") }
      authoritative.reload
      closed_at_before = authoritative.closed_at
      updated_before = authoritative.updated_at

      tamper_at = T0 + 3.days
      travel_to(tamper_at) do
        assert_refused { stale.update_columns(updated_at: tamper_at) }
      end

      authoritative.reload
      assert_equal closed_at_before, authoritative.closed_at
      assert_equal updated_before, authoritative.updated_at
    end
  end

  test "stale routed instance refuses touch after another instance closes" do
    with_tenant(TENANT) do
      stale = housing_need_identified!(patient: "pt_118_r5_b_stale_touch")
      travel_to(T0) { assert stale.route!(RESOURCE), stale.errors.full_messages.inspect }

      authoritative = Corvid::SocialCareReferral.find(stale.id)
      travel_to(T0) { assert authoritative.close!("patient_declined") }
      authoritative.reload
      closed_at_before = authoritative.closed_at
      updated_before = authoritative.updated_at

      tamper_at = T0 + 3.days
      travel_to(tamper_at) do
        assert_refused { stale.touch }
      end

      authoritative.reload
      assert_equal closed_at_before, authoritative.closed_at
      assert_equal updated_before, authoritative.updated_at
    end
  end

  # -- C. increment! / decrement! touch: bypasses guarded overrides ----------

  test "increment! with touch routed_at on routed referral is refused and leaves routed_at at T0" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_r5_c_inc_routed")
      updated_before = referral.updated_at

      travel_to(T0 + 3.days) do
        assert_refused { referral.increment!(:id, 0, touch: :routed_at) }
      end

      referral.reload
      assert_equal T0, referral.routed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  test "increment! with touch closed_at on closed referral is refused and leaves closed_at unchanged" do
    with_tenant(TENANT) do
      referral = closed_housing!(patient: "pt_118_r5_c_inc_closed")
      closed_before = referral.closed_at
      updated_before = referral.updated_at

      travel_to(T0 + 3.days) do
        assert_refused { referral.increment!(:id, 0, touch: :closed_at) }
      end

      referral.reload
      assert_equal closed_before, referral.closed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  test "decrement! with touch routed_at on routed referral is refused and leaves routed_at at T0" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_r5_c_dec_routed")
      updated_before = referral.updated_at

      travel_to(T0 + 3.days) do
        assert_refused { referral.decrement!(:id, 0, touch: :routed_at) }
      end

      referral.reload
      assert_equal T0, referral.routed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  # -- Positive control: open, fully loaded, fresh ----------------------------

  test "open need_identified referral still allows update_columns updated_at and plain touch" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_r5_positive_open")
      new_updated_at = T0 + 1.hour

      travel_to(new_updated_at) do
        assert referral.update_columns(updated_at: new_updated_at)
      end

      referral.reload
      assert_equal new_updated_at, referral.updated_at

      touch_at = T0 + 1.hour + 10.minutes
      travel_to(touch_at) do
        assert referral.touch
      end

      referral.reload
      assert_equal touch_at, referral.updated_at
    end
  end
end
