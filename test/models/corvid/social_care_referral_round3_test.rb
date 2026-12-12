# frozen_string_literal: true

require "test_helper"

# corvid#118 amendment 6: round-3 review — touch lifecycle, delete, row-lock races.
class Corvid::SocialCareReferralRound3Test < ActiveSupport::TestCase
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

  # -- 1. touch cannot rewrite lifecycle state ---------------------------------

  test "touch refuses lifecycle columns on a routed referral and leaves the row unchanged" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_r3_touch_routed")

      assert_refused { referral.touch(:routed_at) }
      referral.reload
      assert_equal T0, referral.routed_at

      assert_refused { referral.touch(:routed_at, time: Time.utc(2001, 1, 1)) }
      referral.reload
      assert_equal T0, referral.routed_at

      resource_before = referral.community_resource_identifier
      part2_before = referral.part2_restricted

      assert_refused { referral.touch(:community_resource_identifier) }
      referral.reload
      assert_equal resource_before, referral.community_resource_identifier

      assert_refused { referral.touch(:part2_restricted) }
      referral.reload
      assert_equal part2_before, referral.part2_restricted
    end
  end

  test "touch is refused on a closed referral without changing closed_at or updated_at" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_r3_touch_closed")
      travel_to(T0) { assert referral.close!("patient_declined") }
      referral.reload

      closed_before = referral.closed_at
      updated_before = referral.updated_at

      assert_refused { referral.touch }
      assert_refused { referral.touch(:closed_at) }

      referral.reload
      assert_equal closed_before, referral.closed_at
      assert_equal updated_before, referral.updated_at
    end
  end

  test "plain touch on an open referral still works" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_r3_touch_open")
      touch_at = T0 + 2.hours

      travel_to(touch_at) do
        assert referral.touch
      end

      referral.reload
      assert_equal touch_at, referral.updated_at
    end
  end

  # -- 2. instance delete is refused ------------------------------------------

  test "delete is refused for screened open housing and closed referrals" do
    with_tenant(TENANT) do
      screened = create_referral(patient: "pt_118_r3_del_screened")
      open_housing = housing_need_identified!(patient: "pt_118_r3_del_open")
      closed = routed_housing!(patient: "pt_118_r3_del_closed")
      travel_to(T0) { assert closed.close!("patient_declined") }

      [ screened, open_housing, closed.reload ].each do |referral|
        id = referral.id

        assert_refused { referral.delete }
        assert Corvid::SocialCareReferral.unscoped.exists?(id), "row #{id} must remain after delete"
      end
    end
  end
end

# -- 3. row lock decides concurrent transitions (non-transactional) -----------

class Corvid::SocialCareReferralRowLockRound3Test < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  TENANT = "tnt_118"
  FACILITY = "fac_118"
  T0 = Time.utc(2026, 6, 10, 14, 0, 0)

  teardown do
    Corvid::SocialCareReferral.unscoped.where(tenant_identifier: TENANT).delete_all
  end

  test "second route! loses after the first commits from a held row lock" do
    with_tenant(TENANT) do
      referral = Corvid::SocialCareReferral.create!(
        facility_identifier: FACILITY, patient_identifier: "pt_118_r3_lock"
      )
      assert referral.identify_need!("housing")
      id = referral.id

      a_routed = Queue.new
      release_a = Queue.new

      results = { a: nil, b: :not_run }
      errors = { a: nil, b: nil }

      thread_a = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Corvid::TenantContext.with_tenant(TENANT) do
            ActiveRecord::Base.transaction do
              locked = Corvid::SocialCareReferral.find(id)
              results[:a] = travel_to(T0) { locked.route!("res_118_a") }
              a_routed << true
              release_a.pop
            end
          rescue StandardError => e
            errors[:a] = e
          end
        end
      end

      assert a_routed.pop, "thread A did not finish routing before commit"

      thread_b = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Corvid::TenantContext.with_tenant(TENANT) do
            copy = Corvid::SocialCareReferral.find(id)
            results[:b] = travel_to(T0) { copy.route!("res_118_b") }
          rescue StandardError => e
            errors[:b] = e
          end
        end
      end

      sleep 0.5
      release_a << :commit

      assert thread_a.join(10), "thread A hung"
      assert thread_b.join(10), "thread B hung"

      assert_nil errors[:a], "thread A error: #{errors[:a]}"
      assert_nil errors[:b], "thread B error: #{errors[:b]}"

      assert_equal true, results[:a]
      assert_equal false, results[:b]

      final = Corvid::SocialCareReferral.find(id)
      assert_equal "routed", final.status
      assert_equal "res_118_a", final.community_resource_identifier
    end
  end
end
