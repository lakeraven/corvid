# frozen_string_literal: true

require "test_helper"

# Issue #328, first slice: evaluate a referral against the tenant's
# payer_of_last_resort policy. Absence never verifies: a missing row, an
# unreadable or stale row, no policy in force, or more than one policy in
# force is could_not_determine, never no_alternate_resource.
class Corvid::AlternateResourcePolicyEvaluatorTest < ActiveSupport::TestCase
  TENANT = "tnt_arp_alpha"
  OTHER_TENANT = "tnt_arp_beta"
  NOW = "2025-06-15 12:00:00 UTC"
  DOS = Date.new(2025, 6, 15)
  # Historical fixture: when the policies of these tests were recorded. The
  # database clock records a policy (owner decision 3), so travel_to cannot
  # place one in 2025; create_policy! backdates it here instead.
  POLICY_RECORDED_AT = Time.utc(2025, 6, 14, 12, 0, 0)
  TYPES = Corvid::AlternateResourceCheck::RESOURCE_TYPES

  # -- Determined outcomes ---------------------------------------------------

  test "all twelve current unavailable with a resolved policy is no_alternate_resource" do
    at_now do
      policy = create_policy!
      referral = create_referral
      create_twelve!(referral)

      result = evaluate(referral)
      assert_equal "no_alternate_resource", result.outcome
      assert_nil result.reason
      assert_equal policy, result.policy
      assert_equal "federal_baseline", result.policy_key
      assert_equal 1, result.policy_version
      assert_equal "payer_of_last_resort", result.rule_type
      assert(result.sources.all? { |s| s["finding"] == "unavailable" })
    end
  end

  test "mixed unavailable statuses that are all current are no_alternate_resource" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral, "medicare_a" => "exhausted", "medicaid" => "denied",
        "private_insurance" => "coordinated")

      result = evaluate(referral)
      assert_equal "no_alternate_resource", result.outcome
      assert_nil result.reason
    end
  end

  test "a current enrolled row is alternate_resource_available" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral, "private_insurance" => "enrolled")

      result = evaluate(referral)
      assert_equal "alternate_resource_available", result.outcome
      assert_nil result.reason
      assert_equal "available", source_for(result, "private_insurance")["finding"]
      assert_equal "enrolled", source_for(result, "private_insurance")["status"]
    end
  end

  test "an available finding wins over unknown findings" do
    at_now do
      create_policy!
      referral = create_referral
      create_check!(referral, "medicaid", "enrolled")

      result = evaluate(referral)
      assert_equal "alternate_resource_available", result.outcome
      assert_nil result.reason
    end
  end

  # -- could_not_determine: unverified resources -----------------------------

  test "a referral with no check rows is could_not_determine unverified_resources" do
    at_now do
      create_policy!
      referral = create_referral

      result = evaluate(referral)
      assert_could_not_determine(result, "unverified_resources")
      assert(result.sources.all? { |s| s["finding"] == "unknown" && s["status"].nil? })
    end
  end

  test "one missing row is could_not_determine with status nil and finding unknown" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      referral.alternate_resource_checks.find_by!(resource_type: "charity_care").destroy!

      result = evaluate(referral)
      assert_could_not_determine(result, "unverified_resources")
      source = source_for(result, "charity_care")
      assert_nil source["status"]
      assert_equal "unknown", source["finding"]
    end
  end

  test "a stale unavailable row is unknown and could_not_determine" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      # medicaid max age is 30 days.
      referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
        .update!(checked_at: 31.days.ago)

      result = evaluate(referral)
      assert_could_not_determine(result, "unverified_resources")
      assert_equal "not_enrolled", source_for(result, "medicaid")["status"]
      assert_equal "unknown", source_for(result, "medicaid")["finding"]
    end
  end

  test "an unavailable row checked after as_of is unknown" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      referral.alternate_resource_checks.find_by!(resource_type: "va_benefits")
        .update!(checked_at: 1.hour.from_now)

      result = evaluate(referral)
      assert_could_not_determine(result, "unverified_resources")
      assert_equal "unknown", source_for(result, "va_benefits")["finding"]
    end
  end

  test "an unavailable row with nil checked_at is unknown" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      referral.alternate_resource_checks.find_by!(resource_type: "workers_comp").update_columns(checked_at: nil)

      result = evaluate(referral)
      assert_could_not_determine(result, "unverified_resources")
      assert_equal "unknown", source_for(result, "workers_comp")["finding"]
    end
  end

  test "pending_enrollment is unknown, not available" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral, "medicaid" => "pending_enrollment")

      result = evaluate(referral)
      assert_could_not_determine(result, "unverified_resources")
      assert_equal "pending_enrollment", source_for(result, "medicaid")["status"]
      assert_equal "unknown", source_for(result, "medicaid")["finding"]
    end
  end

  test "not_checked and checking rows are unknown" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral, "medicare_b" => "not_checked", "medicare_d" => "checking")

      result = evaluate(referral)
      assert_could_not_determine(result, "unverified_resources")
      assert_equal "unknown", source_for(result, "medicare_b")["finding"]
      assert_equal "not_checked", source_for(result, "medicare_b")["status"]
      assert_equal "unknown", source_for(result, "medicare_d")["finding"]
      assert_equal "checking", source_for(result, "medicare_d")["status"]
    end
  end

  test "an enrolled row outside its coverage period is unknown, not available" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      referral.alternate_resource_checks.find_by!(resource_type: "private_insurance").update!(
        status: "enrolled",
        checked_at: 1.day.ago,
        coverage_start: Date.new(2024, 1, 1),
        coverage_end: Date.new(2024, 12, 31),
        renewal_date: nil
      )

      result = evaluate(referral)
      assert_could_not_determine(result, "unverified_resources")
      assert_equal "enrolled", source_for(result, "private_insurance")["status"]
      assert_equal "unknown", source_for(result, "private_insurance")["finding"]
    end
  end

  test "an exhausted row whose benefit period ended before the date of service is unknown" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)
      referral.alternate_resource_checks.find_by!(resource_type: "medicaid").update!(
        status: "exhausted",
        checked_at: 1.day.ago,
        coverage_start: Date.new(2025, 1, 1),
        coverage_end: Date.new(2025, 6, 10)
      )

      result = evaluate(referral)
      assert_could_not_determine(result, "unverified_resources")
      assert_equal "unknown", source_for(result, "medicaid")["finding"]
    end
  end

  # -- could_not_determine: policy resolution --------------------------------

  test "no policy in force is could_not_determine no_policy_in_force even when all twelve are unavailable" do
    at_now do
      referral = create_referral
      create_twelve!(referral)

      result = evaluate(referral)
      assert_could_not_determine(result, "no_policy_in_force")
      assert_no_policy_fields(result)
      assert_equal TYPES.size, result.sources.size
      assert(result.sources.all? { |s| s["finding"] == "unavailable" }, "sources are still evaluated")
    end
  end

  test "no policy in force wins over an available finding" do
    at_now do
      referral = create_referral
      create_twelve!(referral, "medicaid" => "enrolled")

      result = evaluate(referral)
      assert_could_not_determine(result, "no_policy_in_force")
      assert_equal "available", source_for(result, "medicaid")["finding"]
    end
  end

  test "an expired policy is no_policy_in_force" do
    at_now do
      create_policy!(effective_on: Date.new(2025, 1, 1), expires_on: DOS - 1)
      referral = create_referral
      create_twelve!(referral)

      assert_could_not_determine(evaluate(referral), "no_policy_in_force")
    end
  end

  test "a policy effective after the date of service is no_policy_in_force" do
    at_now do
      create_policy!(effective_on: DOS + 1)
      referral = create_referral
      create_twelve!(referral)

      assert_could_not_determine(evaluate(referral), "no_policy_in_force")
    end
  end

  test "a policy recorded after as_of is no_policy_in_force" do
    with_tenant(TENANT) do
      as_of = Time.zone.parse(NOW)
      referral = nil
      travel_to(as_of) do
        referral = create_referral
        create_twelve!(referral)
      end
      # Recorded by the database clock now, long after as_of.
      policy = create_policy!(recorded_at: nil)
      assert_operator policy.reload.created_at, :>, as_of

      result = Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: as_of)
      assert_could_not_determine(result, "no_policy_in_force")
      assert_no_policy_fields(result)
    end
  end

  test "two policies in force is could_not_determine ambiguous_policy" do
    at_now do
      create_policy!(policy_key: "federal_baseline")
      create_policy!(policy_key: "site_baseline", effective_on: Date.new(2025, 3, 1))
      referral = create_referral
      create_twelve!(referral)

      result = evaluate(referral)
      assert_could_not_determine(result, "ambiguous_policy")
      assert_no_policy_fields(result)
      assert(result.sources.all? { |s| s["finding"] == "unavailable" }, "sources are still evaluated")
    end
  end

  test "replay: an as_of before a later backdated retirement stays ambiguous_policy after it" do
    with_tenant(TENANT) do
      as_of = Time.zone.parse(NOW)
      retired = create_policy!(policy_key: "federal_baseline", recorded_at: as_of - 1.day)
      create_policy!(policy_key: "site_baseline", recorded_at: as_of - 1.day)
      referral = nil
      travel_to(as_of) do
        referral = create_referral
        create_twelve!(referral)
      end

      before = Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: as_of)
      assert_could_not_determine(before, "ambiguous_policy")
      assert_no_policy_fields(before)

      # The retirement is recorded by the database clock, after as_of.
      retired.update!(expires_on: DOS - 1)
      assert_operator retired.reload.expires_on_recorded_at, :>, as_of

      after = Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: as_of)
      assert_could_not_determine(after, "ambiguous_policy")
      assert_no_policy_fields(after)
      assert_equal before.sources, after.sources
    end
  end

  # -- Tenant isolation ------------------------------------------------------

  test "another tenant's policy never applies to this tenant's referral" do
    travel_to Time.zone.parse(NOW) do
      with_tenant(OTHER_TENANT) { create_policy! }
      with_tenant(TENANT) do
        referral = create_referral
        create_twelve!(referral)

        result = evaluate(referral)
        assert_could_not_determine(result, "no_policy_in_force")
        assert_no_policy_fields(result)
      end
    end
  end

  test "another tenant's policy does not make this tenant's resolution ambiguous" do
    travel_to Time.zone.parse(NOW) do
      with_tenant(OTHER_TENANT) { create_policy! }
      with_tenant(TENANT) do
        mine = create_policy!
        referral = create_referral
        create_twelve!(referral)

        result = evaluate(referral)
        assert_equal "no_alternate_resource", result.outcome
        assert_equal mine, result.policy
        assert_equal TENANT, result.policy.tenant_identifier
      end
    end
  end

  test "policy resolution uses the referral's tenant" do
    travel_to Time.zone.parse(NOW) do
      beta_referral = with_tenant(OTHER_TENANT) do
        referral = create_referral
        create_twelve!(referral)
        referral
      end
      alpha_policy = with_tenant(TENANT) { create_policy! }

      result = with_tenant(OTHER_TENANT) { evaluate(beta_referral) }
      assert_could_not_determine(result, "no_policy_in_force")
      refute_equal alpha_policy, result.policy
    end
  end

  test "an ambient context of another tenant does not lend its policy to the referral" do
    travel_to Time.zone.parse(NOW) do
      beta_referral = with_tenant(OTHER_TENANT) do
        referral = create_referral
        create_twelve!(referral)
        referral
      end
      with_tenant(TENANT) { create_policy! }

      # Refusing to evaluate across tenants is also fail-closed; applying
      # the ambient tenant's policy is not.
      result = begin
        with_tenant(TENANT) { evaluate(beta_referral) }
      rescue StandardError => e
        raise if e.is_a?(NameError) # includes NoMethodError: a missing API is not a refusal

        nil
      end
      if result.nil?
        pass
        next
      end

      refute_equal "no_alternate_resource", result.outcome
      assert_nil result.policy
      assert_nil result.policy_key
    end
  end

  # -- Sources shape ---------------------------------------------------------

  test "sources has one string-keyed hash per resource type in RESOURCE_TYPES order" do
    at_now do
      create_policy!
      referral = create_referral
      create_check!(referral, "medicaid", "not_enrolled")

      result = evaluate(referral)
      assert_kind_of Array, result.sources
      assert_equal TYPES, result.sources.map { |s| s["resource_type"] }
      result.sources.each do |source|
        assert_equal %w[finding resource_type status], source.keys.sort
        assert_includes %w[unavailable available unknown], source["finding"]
      end
      assert_equal "not_enrolled", source_for(result, "medicaid")["status"]
      assert_equal "unavailable", source_for(result, "medicaid")["finding"]
    end
  end

  # -- Consistency with all_exhausted? ---------------------------------------

  test "no_alternate_resource exactly when all_exhausted? is true" do
    fixtures = {
      "all current not_enrolled" => ->(r) { create_twelve!(r) },
      "mixed current unavailable" => ->(r) {
        create_twelve!(r, "medicare_a" => "exhausted", "va_benefits" => "denied", "auto_insurance" => "coordinated")
      },
      "one stale" => ->(r) {
        create_twelve!(r)
        r.alternate_resource_checks.find_by!(resource_type: "medicaid").update!(checked_at: 31.days.ago)
      },
      "one missing" => ->(r) {
        create_twelve!(r)
        r.alternate_resource_checks.find_by!(resource_type: "tribal_program").destroy!
      },
      "one enrolled" => ->(r) { create_twelve!(r, "state_program" => "enrolled") },
      "one pending_enrollment" => ->(r) { create_twelve!(r, "state_program" => "pending_enrollment") },
      "none" => ->(_r) { }
    }

    at_now do
      create_policy!
      fixtures.each do |name, setup|
        referral = create_referral
        setup.call(referral)
        exhausted = Corvid::AlternateResourceCheck.all_exhausted?(referral, date_of_service: DOS, as_of: Time.current)
        result = evaluate(referral)

        assert_equal exhausted, result.outcome == "no_alternate_resource",
          "#{name}: outcome #{result.outcome} disagrees with all_exhausted? #{exhausted}"
      end
    end
  end

  # -- Arguments -------------------------------------------------------------

  # Owner decision 4: the default as_of, the app clock read before the
  # query on the same host, is placeable, so a policy recorded just before
  # resolves normally. No travel_to: the app clock is the real one.
  test "as_of defaults to Time.current and resolves a policy recorded just before" do
    with_tenant(TENANT) do
      policy = create_policy!(recorded_at: nil)
      referral = create_referral
      create_twelve!(referral)

      result = Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS)
      assert_equal "no_alternate_resource", result.outcome
      assert_equal policy, result.policy
    end
  end

  # -- could_not_determine: as_of not placeable ------------------------------
  #
  # Owner decision 4: an as_of at or after the database's current time may
  # still gain policies recorded at or before it, so it is could not
  # determine, never a policy match.

  test "an as_of after the database clock is could_not_determine as_of_not_placeable" do
    with_tenant(TENANT) do
      create_policy!(recorded_at: nil)
      referral = create_referral
      create_twelve!(referral)
      assert_equal "no_alternate_resource",
        Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: database_now).outcome,
        "precondition: the policy resolves as of now"

      [ 1.minute, 1.day ].each do |ahead|
        result = Corvid::AlternateResourcePolicyEvaluator.evaluate(
          referral, date_of_service: DOS, as_of: database_now + ahead
        )
        assert_could_not_determine(result, "as_of_not_placeable")
        assert_no_policy_fields(result)
        assert_equal TYPES, result.sources.map { |s| s["resource_type"] }
      end
    end
  end

  test "an as_of after the database clock is as_of_not_placeable with no policy recorded either" do
    with_tenant(TENANT) do
      referral = create_referral
      create_twelve!(referral)

      result = Corvid::AlternateResourcePolicyEvaluator.evaluate(
        referral, date_of_service: DOS, as_of: database_now + 1.hour
      )
      assert_could_not_determine(result, "as_of_not_placeable")
      assert_no_policy_fields(result)
    end
  end

  test "the default as_of under an app clock moved ahead by travel_to is as_of_not_placeable" do
    with_tenant(TENANT) do
      create_policy!(recorded_at: nil)
      referral = create_referral
      create_twelve!(referral)

      result = travel_to(Time.utc(2031, 9, 1, 9, 0, 0)) do
        Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS)
      end
      assert_could_not_determine(result, "as_of_not_placeable")
      assert_no_policy_fields(result)
    end
  end

  test "evaluate raises ArgumentError when date_of_service is not exactly a Date" do
    at_now do
      create_policy!
      referral = create_referral
      [ nil, "2025-06-15", DateTime.new(2025, 6, 15), Time.current ].each do |bad|
        assert_raises(ArgumentError, "date_of_service #{bad.inspect}") do
          Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: bad, as_of: Time.current)
        end
      end
    end
  end

  test "evaluate raises ArgumentError when as_of is not a Time" do
    at_now do
      create_policy!
      referral = create_referral
      [ nil, DOS, "2025-06-15 12:00:00" ].each do |bad|
        assert_raises(ArgumentError, "as_of #{bad.inspect}") do
          Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: bad)
        end
      end
    end
  end

  # -- record! ---------------------------------------------------------------

  test "record! evaluates and creates one application from the result" do
    at_now do
      create_policy!
      referral = create_referral
      create_twelve!(referral)

      application = nil
      assert_difference -> { Corvid::AlternateResourcePolicyApplication.count }, 1 do
        application = Corvid::AlternateResourcePolicyEvaluator.record!(
          referral, date_of_service: DOS, as_of: Time.current
        )
      end
      assert_kind_of Corvid::AlternateResourcePolicyApplication, application
      assert application.persisted?
      assert_equal "no_alternate_resource", application.outcome
    end
  end

  private

  def at_now(&block)
    travel_to(Time.zone.parse(NOW)) { with_tenant(TENANT, &block) }
  end

  def evaluate(referral)
    Corvid::AlternateResourcePolicyEvaluator.evaluate(referral, date_of_service: DOS, as_of: Time.current)
  end

  def assert_could_not_determine(result, reason)
    assert_equal "could_not_determine", result.outcome
    assert_equal reason, result.reason
  end

  def assert_no_policy_fields(result)
    assert_nil result.policy
    assert_nil result.policy_key
    assert_nil result.policy_version
    assert_nil result.rule_type
  end

  def source_for(result, type)
    result.sources.find { |s| s["resource_type"] == type } || flunk("no source for #{type}")
  end

  # Creates a policy and, unless recorded_at is nil, backdates its recorded
  # moments to recorded_at (a historical fixture; see
  # backdate_policy_recording!). recorded_at nil keeps the database clock.
  def create_policy!(policy_key: "federal_baseline", version: 1, effective_on: Date.new(2025, 1, 1), expires_on: nil,
    recorded_at: POLICY_RECORDED_AT)
    policy = Corvid::AlternateResourcePolicy.create!(
      policy_key: policy_key,
      version: version,
      rule_type: "payer_of_last_resort",
      effective_on: effective_on,
      expires_on: expires_on
    )
    recorded_at.nil? ? policy : backdate_policy_recording!(policy, to: recorded_at)
  end

  def create_case
    Corvid::Case.create!(
      patient_identifier: "pt_arp_#{SecureRandom.hex(4)}",
      lifecycle_status: "intake",
      facility_identifier: "fac_arp_test"
    )
  end

  def create_referral
    Corvid::PrcReferral.create!(
      case: create_case,
      referral_identifier: "ref_#{SecureRandom.hex(4)}",
      facility_identifier: "fac_arp_test"
    )
  end

  # A check current for DOS at Time.current (checked one day ago).
  def create_check!(referral, type, status)
    check = Corvid::AlternateResourceCheck.create!(prc_referral: referral, resource_type: type, status: status)
    stamp_alternate_resource_check_current!(check, date_of_service: DOS, as_of: 1.day.ago)
    check
  end

  def create_twelve!(referral, overrides = {})
    TYPES.each { |type| create_check!(referral, type, overrides.fetch(type, "not_enrolled")) }
  end
end
