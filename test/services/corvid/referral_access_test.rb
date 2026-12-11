# frozen_string_literal: true

require "test_helper"

# corvid#86 slice 1: fail-closed read gate — external visibility is permitted only
# when a matching, unrevoked, unexpired grant exists. The check is read-only.
class Corvid::ReferralAccessTest < ActiveSupport::TestCase
  TENANT = "tnt_86"
  OTHER_TENANT = "tnt_86_other"
  FACILITY = "fac_86"
  STAFF = "staff_86"
  GRANTEE = "ext_prov_86"
  OTHER_GRANTEE = "ext_prov_86_other"
  T0 = Time.utc(2026, 6, 1, 12, 0, 0)
  EXPIRES = T0 + 30.days

  FORBIDDEN_SUMMARY_KEYS = %i[
    patient_identifier case authorization_number estimated_cost medical_priority
  ].freeze

  def build_referral(suffix = "a", status: "submitted")
    kase = Corvid::Case.create!(patient_identifier: "pt_86_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(
      case: kase, referral_identifier: "rf_86_#{suffix}", facility_identifier: FACILITY, status: status
    )
  end

  def grant(referral, grantee: GRANTEE, expires_at: EXPIRES, **extra)
    Corvid::ReferralAccessGrant.create!(
      { prc_referral: referral, facility_identifier: FACILITY, grantee_identifier: grantee,
        granted_by_identifier: STAFF, expires_at: expires_at }.merge(extra)
    )
  end

  def check(grantee:, referral:, at: T0 + 1.day)
    travel_to(at) { Corvid::ReferralAccess.check(grantee_identifier: grantee, prc_referral: referral) }
  end

  test "ReferralAccess and ReferralAccess::Decision are defined" do
    assert defined?(Corvid::ReferralAccess)
    assert defined?(Corvid::ReferralAccess::Decision)
  end

  test "permitted when an unrevoked grant exists and at is strictly before expires_at" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) { grant(referral) }

      decision = check(grantee: GRANTEE, referral: referral, at: EXPIRES - 1.second)
      assert decision.permitted?
      assert_equal :granted, decision.reason
      assert_instance_of Corvid::ReferralAccess::Decision, decision
    end
  end

  test "permitted summary exposes only referral_identifier and status" do
    with_tenant(TENANT) do
      referral = build_referral("sum", status: "authorized")
      travel_to(T0) { grant(referral) }

      decision = check(grantee: GRANTEE, referral: referral)
      assert decision.permitted?
      assert_equal Set.new(%i[referral_identifier status]), decision.summary.keys.to_set
      assert_equal "rf_86_sum", decision.summary[:referral_identifier]
      assert_equal "authorized", decision.summary[:status]
      FORBIDDEN_SUMMARY_KEYS.each do |key|
        refute decision.summary.key?(key), "summary must not include #{key}"
      end
    end
  end

  test "denied with no_grant when no grant matches grantee and referral" do
    with_tenant(TENANT) do
      referral = build_referral
      other_referral = build_referral("b")
      travel_to(T0) do
        grant(other_referral)
        grant(referral, grantee: OTHER_GRANTEE)
      end

      assert_denied check(grantee: GRANTEE, referral: referral), :no_grant
      assert_denied check(grantee: OTHER_GRANTEE, referral: other_referral), :no_grant
    end
  end

  test "denied with expired when at is on or after expires_at" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) { grant(referral, expires_at: EXPIRES) }

      assert_denied check(grantee: GRANTEE, referral: referral, at: EXPIRES), :expired
      assert_denied check(grantee: GRANTEE, referral: referral, at: EXPIRES + 1.second), :expired
    end
  end

  test "denied with revoked when the grant was revoked even if not expired" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) do
        row = grant(referral)
        row.revoke!(by: "staff_86_revoker")
      end

      assert_denied check(grantee: GRANTEE, referral: referral), :revoked
    end
  end

  test "permitted when any matching grant is unexpired and unrevoked among several" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) do
        revoked = grant(referral, expires_at: EXPIRES)
        revoked.revoke!(by: "staff_86_revoker")
        grant(referral, expires_at: EXPIRES + 10.days)
      end

      decision = check(grantee: GRANTEE, referral: referral)
      assert decision.permitted?
      assert_equal :granted, decision.reason
    end
  end

  test "could_not_determine when grantee or referral are absent or malformed" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) { grant(referral) }

      [ nil, "", "   " ].each do |blank|
        assert_denied check(grantee: blank, referral: referral), :could_not_determine
      end

      [ "ext\0x", "\xff".dup.force_encoding("UTF-8") ].each do |malformed|
        assert_denied check(grantee: malformed, referral: referral), :could_not_determine
      end

      utf16_grantee = GRANTEE.encode("UTF-16LE")
      assert_denied check(grantee: utf16_grantee, referral: referral), :could_not_determine

      binary_grantee = "\xff".b
      assert_denied check(grantee: binary_grantee, referral: referral), :could_not_determine

      unsaved = Corvid::PrcReferral.new(referral_identifier: "rf_86_unsaved", facility_identifier: FACILITY)
      assert_denied check(grantee: GRANTEE, referral: nil), :could_not_determine
      assert_denied check(grantee: GRANTEE, referral: unsaved), :could_not_determine
    end
  end

  test "US-ASCII grantee string still matches a grant stored under the same bytes" do
    with_tenant(TENANT) do
      referral = build_referral("ascii_grantee")
      ascii_grantee = GRANTEE.encode("US-ASCII")
      travel_to(T0) { grant(referral, grantee: GRANTEE) }

      decision = check(grantee: ascii_grantee, referral: referral)
      assert decision.permitted?
      assert_equal :granted, decision.reason
    end
  end

  test "check raises MissingTenantContextError without tenant context (ADR 0002 fail-loud)" do
    referral = nil
    with_tenant(TENANT) do
      referral = build_referral("no_tenant_ctx")
      travel_to(T0) { grant(referral) }
    end

    Corvid::TenantContext.reset!
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::ReferralAccess.check(grantee_identifier: GRANTEE, prc_referral: referral)
    end
  end

  test "check rejects a caller-supplied at keyword" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) { grant(referral) }

      assert_raises(ArgumentError) do
        Corvid::ReferralAccess.check(grantee_identifier: GRANTEE, prc_referral: referral, at: T0)
      end
    end
  end

  test "check never creates or mutates grants" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) { grant(referral) }

      before_count = Corvid::ReferralAccessGrant.count
      before_attributes = Corvid::ReferralAccessGrant.order(:id).map(&:attributes)

      check(grantee: GRANTEE, referral: referral)
      check(grantee: "unknown", referral: referral)

      assert_equal before_count, Corvid::ReferralAccessGrant.count
      after_attributes = Corvid::ReferralAccessGrant.order(:id).map(&:attributes)
      assert_equal before_attributes, after_attributes
    end
  end

  test "grants in another tenant are invisible to the check" do
    referral = nil
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) { grant(referral) }
    end

    with_tenant(OTHER_TENANT) do
      assert_denied check(grantee: GRANTEE, referral: referral), :no_grant
    end
  end

  test "denied decisions have nil summary" do
    with_tenant(TENANT) do
      referral = build_referral
      decision = check(grantee: GRANTEE, referral: referral)
      refute decision.permitted?
      assert_nil decision.summary
    end
  end

  private

  def assert_denied(decision, reason)
    refute decision.permitted?, "expected denied, got permitted (#{decision.reason})"
    assert_equal reason, decision.reason
    assert_nil decision.summary
  end
end
