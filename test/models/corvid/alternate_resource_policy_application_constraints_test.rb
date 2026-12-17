# frozen_string_literal: true

require "test_helper"

# Issue #328: constraints on the alternate-resource policy audit row beyond
# the spec files, and the evaluator's refusal to mix tenants.
class Corvid::AlternateResourcePolicyApplicationConstraintsTest < ActiveSupport::TestCase
  TENANT = "tnt_arp_alpha"
  OTHER_TENANT = "tnt_arp_beta"
  NOW = "2025-06-15 12:00:00 UTC"
  DOS = Date.new(2025, 6, 15)
  # Historical fixture: when the policies of these tests were recorded (see
  # backdate_policy_recording!); travel_to does not move the database clock.
  POLICY_RECORDED_AT = Time.utc(2025, 6, 14, 12, 0, 0)

  test "database rejects a determined outcome without a policy" do
    at_now do
      application = Corvid::AlternateResourcePolicyEvaluator.record!(create_referral, date_of_service: DOS, as_of: Time.current)
      assert_nil application.alternate_resource_policy_id

      assert_db_rejects(application, outcome: "no_alternate_resource", reason: nil)
      assert_db_rejects(application, outcome: "alternate_resource_available", reason: nil)
    end
  end

  test "database rejects sources that are not a JSON array" do
    at_now do
      application = Corvid::AlternateResourcePolicyEvaluator.record!(create_referral, date_of_service: DOS, as_of: Time.current)
      assert_db_rejects(application, sources: { "resource_type" => "medicaid" })
    end
  end

  test "a determined outcome without a policy is invalid" do
    at_now do
      application = build_application(create_referral, outcome: "no_alternate_resource", reason: nil)
      refute application.valid?
      assert application.errors[:alternate_resource_policy].any?
    end
  end

  test "no_policy_in_force naming a policy is invalid" do
    at_now do
      policy = create_policy!
      application = build_application(
        create_referral,
        alternate_resource_policy: policy, policy_key: policy.policy_key,
        policy_version: policy.version, rule_type: policy.rule_type
      )
      refute application.valid?
      assert application.errors[:alternate_resource_policy].any?
    end
  end

  test "policy key, version and rule_type must match the referenced policy" do
    at_now do
      policy = create_policy!
      application = build_application(
        create_referral,
        outcome: "could_not_determine", reason: "unverified_resources",
        alternate_resource_policy: policy, policy_key: policy.policy_key,
        policy_version: policy.version + 1, rule_type: policy.rule_type
      )
      refute application.valid?
      assert application.errors[:alternate_resource_policy].any?
    end
  end

  test "a reason on a determined outcome is invalid" do
    at_now do
      policy = create_policy!
      application = build_application(
        create_referral,
        outcome: "no_alternate_resource", reason: "unverified_resources",
        alternate_resource_policy: policy, policy_key: policy.policy_key,
        policy_version: policy.version, rule_type: policy.rule_type
      )
      refute application.valid?
      assert application.errors[:reason].any?
    end
  end

  # Owner decision 4: as_of_not_placeable is a reason that no policy
  # resolved, so it never names one.
  test "as_of_not_placeable is a known reason for an unresolved policy" do
    assert_includes Corvid::AlternateResourcePolicyApplication::REASONS, "as_of_not_placeable"
    assert_includes Corvid::AlternateResourcePolicyApplication::UNRESOLVED_POLICY_REASONS, "as_of_not_placeable"
  end

  test "as_of_not_placeable without a policy is valid" do
    at_now do
      application = build_application(create_referral, reason: "as_of_not_placeable")
      assert application.valid?, application.errors.full_messages.inspect
    end
  end

  test "as_of_not_placeable naming a policy is invalid" do
    at_now do
      policy = create_policy!
      application = build_application(
        create_referral,
        reason: "as_of_not_placeable",
        alternate_resource_policy: policy, policy_key: policy.policy_key,
        policy_version: policy.version, rule_type: policy.rule_type
      )
      refute application.valid?
      assert application.errors[:alternate_resource_policy].any?
    end
  end

  test "evaluate refuses a referral of another tenant than the current context" do
    travel_to Time.zone.parse(NOW) do
      beta_referral = with_tenant(OTHER_TENANT) { create_referral }
      with_tenant(TENANT) { create_policy! }

      with_tenant(TENANT) do
        assert_raises(Corvid::CrossTenantAccessError) do
          Corvid::AlternateResourcePolicyEvaluator.evaluate(beta_referral, date_of_service: DOS, as_of: Time.current)
        end
        assert_no_difference -> { Corvid::AlternateResourcePolicyApplication.unscoped.count } do
          assert_raises(Corvid::CrossTenantAccessError) do
            Corvid::AlternateResourcePolicyEvaluator.record!(beta_referral, date_of_service: DOS, as_of: Time.current)
          end
        end
      end
    end
  end

  test "evaluate without a tenant context raises" do
    referral = travel_to(Time.zone.parse(NOW)) { with_tenant(TENANT) { create_referral } }

    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: Time.current)
    end
  end

  private

  def at_now(&block)
    travel_to(Time.zone.parse(NOW)) { with_tenant(TENANT, &block) }
  end

  def build_application(referral, **overrides)
    Corvid::AlternateResourcePolicyApplication.new({
      tenant_identifier: referral.tenant_identifier,
      facility_identifier: referral.facility_identifier,
      prc_referral: referral,
      outcome: "could_not_determine",
      reason: "no_policy_in_force",
      date_of_service: DOS,
      evaluated_at: Time.current,
      sources: []
    }.merge(overrides))
  end

  def create_policy!
    policy = Corvid::AlternateResourcePolicy.create!(
      policy_key: "federal_baseline", version: 1, rule_type: "payer_of_last_resort", effective_on: Date.new(2025, 1, 1)
    )
    backdate_policy_recording!(policy, to: POLICY_RECORDED_AT)
  end

  def create_referral
    kase = Corvid::Case.create!(
      patient_identifier: "pt_arp_#{SecureRandom.hex(4)}", lifecycle_status: "intake", facility_identifier: "fac_arp_test"
    )
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "ref_#{SecureRandom.hex(4)}", facility_identifier: "fac_arp_test")
  end

  def assert_db_rejects(record, attrs)
    assert_raises(ActiveRecord::StatementInvalid, "expected the database to reject #{attrs.inspect}") do
      record.class.transaction(requires_new: true) do
        record.class.unscoped.where(id: record.id).update_all(attrs)
      end
    end
  end
end
