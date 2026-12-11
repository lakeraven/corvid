# frozen_string_literal: true

require "test_helper"

# corvid#118 amendment 3: a direct save that changes lifecycle columns must
# decide on the current database row, not a stale in-memory copy.
class Corvid::SocialCareReferralStaleSaveTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  TENANT = "tnt_118"
  FACILITY = "fac_118"
  PATIENT = "pt_118_a"
  RESOURCE = "res_118_x"
  T0 = Time.utc(2026, 6, 10, 14, 0, 0)

  def create_referral(patient: PATIENT, facility: FACILITY)
    Corvid::SocialCareReferral.create!(facility_identifier: facility, patient_identifier: patient)
  end

  test "stale identify_need direct save refused after another session identified Part 2 category" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_s1")
      id = referral.id
      a = Corvid::SocialCareReferral.find(id)
      b = Corvid::SocialCareReferral.find(id)

      assert a.identify_need!("substance_use_treatment")

      travel_to(T0) do
        refute b.update(status: "need_identified", need_category: "housing")
      end

      row = Corvid::SocialCareReferral.find(id)
      assert_equal "need_identified", row.status
      assert_equal "substance_use_treatment", row.need_category
      assert row.part2_restricted

      refute Corvid::SocialCareReferral.find(id).route!(RESOURCE)
    end
  end

  test "stale route direct save refused after another session routed housing referral" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_s2")
      assert referral.identify_need!("housing")
      id = referral.id
      a = Corvid::SocialCareReferral.find(id)
      b = Corvid::SocialCareReferral.find(id)

      travel_to(T0) { assert a.route!("res_118_a") }

      travel_to(T0) do
        refute b.update(
          status: "routed",
          community_resource_identifier: "res_118_b",
          routed_at: Time.current
        )
      end

      row = Corvid::SocialCareReferral.find(id)
      assert_equal "routed", row.status
      assert_equal "res_118_a", row.community_resource_identifier
    end
  end

  test "stale outcome_recorded direct save refused after another session closed with patient_declined" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_s3")
      assert referral.identify_need!("housing")
      travel_to(T0) { assert referral.route!("res_118_a") }
      id = referral.id
      a = Corvid::SocialCareReferral.find(id)
      b = Corvid::SocialCareReferral.find(id)

      travel_to(T0) { assert a.close!("patient_declined") }

      travel_to(T0) do
        refute b.update(
          status: "outcome_recorded",
          connection_outcome: "connected",
          need_outcome: "met",
          outcome_recorded_at: Time.current
        )
      end

      row = Corvid::SocialCareReferral.find(id)
      assert_equal "closed", row.status
      assert_equal "patient_declined", row.closure_reason
      assert_nil row.connection_outcome
      assert_nil row.need_outcome
    end
  end

  test "stale close direct save refused after another session closed with no_need_identified" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_s4")
      id = referral.id
      a = Corvid::SocialCareReferral.find(id)
      b = Corvid::SocialCareReferral.find(id)

      travel_to(T0) { assert a.close!("no_need_identified") }

      travel_to(T0) do
        refute b.update(
          status: "closed",
          closure_reason: "patient_declined",
          closed_at: Time.current
        )
      end

      row = Corvid::SocialCareReferral.find(id)
      assert_equal "closed", row.status
      assert_equal "no_need_identified", row.closure_reason
    end
  end

  test "positive control: fresh screened referral direct identify_need save still works" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_s5")
      travel_to(T0) do
        assert referral.update(status: "need_identified", need_category: "food")
      end
      referral.reload
      assert_equal "need_identified", referral.status
      assert_equal "food", referral.need_category
    end
  end
end
