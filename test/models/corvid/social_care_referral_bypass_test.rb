# frozen_string_literal: true

require "test_helper"

# corvid#118 amendment 4: bypass paths (validate-skipping writes, vanished rows,
# caller timestamps, stripping, Part 2 direct route, row locks, destroy).
class Corvid::SocialCareReferralBypassTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  TENANT = "tnt_118"
  FACILITY = "fac_118"
  RESOURCE = "res_118_x"
  T0 = Time.utc(2026, 6, 10, 14, 0, 0)

  LIFECYCLE_ATTRS = %w[
    status need_category part2_restricted community_resource_identifier
    connection_outcome need_outcome closure_reason routed_at outcome_recorded_at closed_at
  ].freeze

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

  def behavioral_health_need_identified!(patient:)
    referral = create_referral(patient: patient)
    assert referral.identify_need!("behavioral_health"), referral.errors.full_messages.inspect
    referral.reload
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

  def lifecycle_snapshot(referral)
    referral.attributes.slice(*LIFECYCLE_ATTRS)
  end

  def delete_row!(referral)
    Corvid::SocialCareReferral.unscoped.where(id: referral.id).delete_all
  end

  def assert_vanished_transition_refused(referral, method_name, *args, **kwargs)
    assert_nothing_raised do
      refute referral.public_send(method_name, *args, **kwargs), "#{method_name} should return false"
    end
    assert referral.errors[:base].any?, referral.errors.full_messages.inspect
  end

  # -- 1. validation-skipping writes refused ---------------------------------

  test "update_attribute and save(validate: false) cannot bypass Part 2 lifecycle guards" do
    with_tenant(TENANT) do
      referral = behavioral_health_need_identified!(patient: "pt_118_bp1a")

      assert_refused { referral.update_attribute(:need_category, "housing") }
      referral.reload
      assert_equal "behavioral_health", referral.need_category
      assert referral.part2_restricted

      fresh = Corvid::SocialCareReferral.find(referral.id)
      assert fresh.save
      assert fresh.reload.part2_restricted
      refute Corvid::SocialCareReferral.find(referral.id).route!(RESOURCE)

      before = lifecycle_snapshot(referral.reload)
      referral.assign_attributes(
        need_category: "housing",
        part2_restricted: false,
        status: "routed",
        community_resource_identifier: RESOURCE,
        routed_at: Time.current
      )
      assert_refused { referral.save(validate: false) }
      assert_equal before, lifecycle_snapshot(referral.reload)
    end
  end

  test "save(validate: false) cannot reopen a closed referral" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_bp1b")
      travel_to(T0) { assert referral.close!("patient_declined") }
      referral.reload

      referral.assign_attributes(status: "need_identified", closure_reason: nil, closed_at: nil)
      assert_refused { referral.save(validate: false) }
      referral.reload
      assert_equal "closed", referral.status
      assert_equal "patient_declined", referral.closure_reason
      assert referral.closed_at.present?
    end
  end

  test "update_attribute cannot change patient_identifier or facility_identifier" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_bp1c")
      patient_before = referral.patient_identifier
      facility_before = referral.facility_identifier

      assert_refused { referral.update_attribute(:patient_identifier, "pt_118_other") }
      assert_refused { referral.update_attribute(:facility_identifier, "fac_118_other") }

      referral.reload
      assert_equal patient_before, referral.patient_identifier
      assert_equal facility_before, referral.facility_identifier
    end
  end

  # -- 2. transitions never raise for a vanished row -------------------------

  test "transition methods return false with base error when the row was deleted" do
    with_tenant(TENANT) do
      housed = housing_need_identified!(patient: "pt_118_bp2a")
      delete_row!(housed)
      assert_vanished_transition_refused(housed, :route!, RESOURCE)

      screened = create_referral(patient: "pt_118_bp2b")
      delete_row!(screened)
      assert_vanished_transition_refused(screened, :identify_need!, "food")

      routed = routed_housing!(patient: "pt_118_bp2c")
      delete_row!(routed)
      assert_vanished_transition_refused(
        routed, :record_outcome!, connection: "connected", need: "met"
      )

      open_screened = create_referral(patient: "pt_118_bp2d")
      delete_row!(open_screened)
      assert_vanished_transition_refused(open_screened, :close!, "patient_declined")
    end
  end

  test "route! with unsaved changes on a deleted row returns false without raising" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_bp2e")
      delete_row!(referral)
      referral.connection_outcome = "connected"
      refute referral.route!(RESOURCE)
      assert referral.errors[:base].any?
    end
  end

  # -- 3. lifecycle timestamps are server time --------------------------------

  test "direct saves must not persist caller-supplied lifecycle timestamps" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_bp3a")
      travel_to(T0) do
        routed_ok = referral.update(
          status: "routed",
          community_resource_identifier: RESOURCE,
          routed_at: Time.utc(1990, 1, 1)
        )
        referral.reload
        if routed_ok
          assert_equal T0, referral.routed_at
        else
          assert_equal "need_identified", referral.status
        end
      end

      routed = routed_housing!(patient: "pt_118_bp3b")
      travel_to(T0) do
        outcome_ok = routed.update(
          status: "outcome_recorded",
          connection_outcome: "connected",
          need_outcome: "met",
          outcome_recorded_at: Time.utc(1980, 1, 1)
        )
        routed.reload
        if outcome_ok
          assert_equal T0, routed.outcome_recorded_at
        else
          assert_equal "routed", routed.status
        end
      end

      open = housing_need_identified!(patient: "pt_118_bp3c")
      travel_to(T0) do
        close_ok = open.update(
          status: "closed",
          closure_reason: "patient_declined",
          closed_at: Time.utc(2099, 1, 1)
        )
        open.reload
        if close_ok
          assert_equal T0, open.closed_at
        else
          refute_equal "closed", open.status
        end
      end
    end
  end

  # -- 4. resource identifiers stored stripped --------------------------------

  test "community_resource_identifier whitespace is stripped or direct save is refused" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_bp4")
      result = referral.update(community_resource_identifier: "  #{RESOURCE}  ")
      referral.reload
      if result
        assert_equal RESOURCE, referral.community_resource_identifier
      else
        assert_nil referral.community_resource_identifier
      end
    end
  end

  # -- 5. Part 2 cannot be routed by direct save ------------------------------

  test "Part 2 need_identified direct route update is refused without raising" do
    with_tenant(TENANT) do
      referral = behavioral_health_need_identified!(patient: "pt_118_bp5")
      refused = referral.update(
        status: "routed",
        community_resource_identifier: RESOURCE,
        routed_at: Time.current
      )
      refute refused
      assert referral.errors.any?
      referral.reload
      assert_equal "need_identified", referral.status
      assert_nil referral.community_resource_identifier
    end
  end

  # -- 7. destroy refused -----------------------------------------------------

  test "destroy and destroy! are refused for screened open and closed referrals" do
    with_tenant(TENANT) do
      screened = create_referral(patient: "pt_118_bp7a")
      open_housing = housing_need_identified!(patient: "pt_118_bp7b")
      closed = routed_housing!(patient: "pt_118_bp7c")
      travel_to(T0) { assert closed.close!("patient_declined") }

      [ screened, open_housing, closed.reload ].each do |referral|
        id = referral.id
        refute referral.destroy
        assert Corvid::SocialCareReferral.unscoped.exists?(id), "row #{id} must remain"

        copy = Corvid::SocialCareReferral.find(id)
        assert_raises(ActiveRecord::RecordNotDestroyed) { copy.destroy! }
        assert Corvid::SocialCareReferral.unscoped.exists?(id)
      end
    end
  end
end

# -- 6. row lock is real (non-transactional) ----------------------------------

class Corvid::SocialCareReferralRowLockBypassTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  TENANT = "tnt_118"
  FACILITY = "fac_118"
  RESOURCE = "res_118_x"
  T0 = Time.utc(2026, 6, 10, 14, 0, 0)

  teardown do
    Corvid::SocialCareReferral.unscoped.where(tenant_identifier: TENANT).delete_all
  end

  test "close! blocks while route! holds the row lock in an open transaction" do
    with_tenant(TENANT) do
      referral = Corvid::SocialCareReferral.create!(
        facility_identifier: FACILITY, patient_identifier: "pt_118_bp6"
      )
      assert referral.identify_need!("housing")
      id = referral.id

      second_result = :not_run
      second_error = nil
      second_thread = nil

      ActiveRecord::Base.transaction do
        locked = Corvid::SocialCareReferral.find(id)
        travel_to(T0) { assert locked.route!(RESOURCE), locked.errors.full_messages.inspect }

        second_thread = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Corvid::TenantContext.with_tenant(TENANT) do
              ActiveRecord::Base.transaction do
                ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = '500ms'")
                begin
                  second_result = Corvid::SocialCareReferral.find(id).close!("patient_declined")
                rescue StandardError => e
                  second_error = e
                end
              end
            end
          end
        end

        assert second_thread.join(15), "second thread did not finish"
      end

      lock_timeout = second_error.is_a?(ActiveRecord::StatementInvalid) &&
                     second_error.message.match?(/lock timeout|canceling statement/i)
      refute_equal true, second_result,
                   "close! must not succeed while route! transaction holds the lock " \
                   "(result=#{second_result.inspect}, error=#{second_error&.class}: #{second_error})"
      assert second_result == false || lock_timeout,
             "expected false or lock timeout, got result=#{second_result.inspect} error=#{second_error.inspect}"

      final = Corvid::SocialCareReferral.find(id)
      assert_equal "routed", final.status
      assert_equal RESOURCE, final.community_resource_identifier
      assert_nil final.closure_reason
      assert_nil final.closed_at
    end
  end
end
