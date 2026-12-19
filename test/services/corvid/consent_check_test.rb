# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# corvid#336 (first slice): the yes/no gate for cross-tenant consent. Default
# deny. A missing grant, a failed lookup, or a malformed request never permits;
# the decision says whether the system determined no or could not determine.
class Corvid::ConsentCheckTest < ActiveSupport::TestCase
  GRANTOR = "tnt_336_a"
  GRANTEE = "tnt_336_b"
  THIRD = "tnt_336_c"
  OTHER_GRANTOR = "tnt_336_d"
  PERSON = "per_336_x"
  PERSON_Y = "per_336_y"
  STAFF = "stf_336_rec"
  REVOKER = "stf_336_rev"
  NOW = Time.utc(2026, 6, 15, 12, 0, 0)
  GRANTED = Time.utc(2026, 5, 1, 9, 0, 0)
  EXPIRES = Time.utc(2026, 11, 1, 9, 0, 0)

  STATUSES = %i[permitted determined_no could_not_determine].freeze

  setup { travel_to(NOW) }
  teardown { travel_back }

  def grant!(tenant: GRANTOR, **attrs)
    with_tenant(tenant) do
      Corvid::ConsentGrant.create!(
        {
          person_identifier: PERSON,
          grantee_tenant_identifier: GRANTEE,
          purpose: "medical_care",
          granted_at: GRANTED,
          expires_at: EXPIRES,
          recorded_by_identifier: STAFF
        }.merge(attrs)
      )
    end
  end

  def request_args(**overrides)
    {
      person_identifier: PERSON,
      grantor_tenant_identifier: GRANTOR,
      grantee_tenant_identifier: GRANTEE,
      purpose: "medical_care"
    }.merge(overrides)
  end

  # Runs the check with the ambient tenant context set to the grantee by
  # default, the realistic caller.
  def decide(context: GRANTEE, **overrides)
    with_tenant(context) { Corvid::ConsentCheck.call(**request_args(**overrides)) }
  end

  def assert_permitted(decision, grant)
    assert_predicate decision, :frozen?
    assert_equal true, decision.permitted?
    assert_equal :permitted, decision.status
    assert_equal :active_grant, decision.reason
    assert_equal grant.id, decision.grant_id
  end

  def assert_denied(decision, status:, reason: nil)
    assert_predicate decision, :frozen?
    assert_equal false, decision.permitted?
    assert_equal status, decision.status
    assert_equal reason, decision.reason if reason
    assert_kind_of Symbol, decision.reason
    assert_nil decision.grant_id
  end

  def assert_invalid(decision)
    assert_denied(decision, status: :could_not_determine, reason: :invalid_request)
  end

  # -- decision shape -----------------------------------------------------------

  test "returns a frozen Decision with a known status" do
    decision = decide
    assert_kind_of Corvid::ConsentCheck::Decision, decision
    assert_predicate decision, :frozen?
    assert_includes STATUSES, decision.status
  end

  test "decision inspect and to_s do not contain the person identifier" do
    person = "per_336_decision_phi"
    grant = grant!(person_identifier: person)
    permitted = decide(person_identifier: person)
    assert_permitted(permitted, grant)
    denied = decide(person_identifier: person, purpose: "benefits_assistance")
    assert_denied(denied, status: :determined_no, reason: :no_grant)

    [ permitted, denied ].each do |decision|
      refute_includes decision.inspect, person
      refute_includes decision.to_s, person
    end
  end

  # -- default deny ----------------------------------------------------------------

  test "no grant at all denies as determined no" do
    assert_denied(decide, status: :determined_no, reason: :no_grant)
  end

  test "with no grants in any tenant, every purpose is denied" do
    Corvid::ConsentGrant::PURPOSES.each do |purpose|
      assert_denied(decide(purpose: purpose), status: :determined_no, reason: :no_grant)
    end
  end

  # -- active grant and time boundaries ----------------------------------------------

  test "an active grant permits and names the grant" do
    grant = grant!
    assert_permitted(decide, grant)
  end

  test "exactly at granted_at the grant permits" do
    grant = grant!
    travel_to(GRANTED) { assert_permitted(decide, grant) }
  end

  test "one second before granted_at the grant is not yet effective" do
    grant!
    travel_to(GRANTED - 1) do
      assert_denied(decide, status: :determined_no, reason: :not_yet_effective)
    end
  end

  test "a grant that starts in the future is not yet effective" do
    grant!(granted_at: NOW + 1.day, expires_at: NOW + 30.days)
    assert_denied(decide, status: :determined_no, reason: :not_yet_effective)
  end

  test "one second before expires_at the grant still permits" do
    grant = grant!
    travel_to(EXPIRES - 1) { assert_permitted(decide, grant) }
  end

  test "exactly at expires_at the grant has expired" do
    grant!
    travel_to(EXPIRES) do
      assert_denied(decide, status: :determined_no, reason: :expired)
    end
  end

  test "after expires_at the grant has expired" do
    grant!
    travel_to(EXPIRES + 30.days) do
      assert_denied(decide, status: :determined_no, reason: :expired)
    end
  end

  # -- revocation -------------------------------------------------------------------

  test "a revoked grant denies immediately, in the same second" do
    grant = grant!
    assert_permitted(decide, grant)
    with_tenant(GRANTOR) { grant.revoke!(by: REVOKER) }
    assert_denied(decide, status: :determined_no, reason: :revoked)
  end

  test "revocation is never undone: clearing revoked_at is refused and the check still denies" do
    grant = grant!
    with_tenant(GRANTOR) do
      grant.revoke!(by: REVOKER)
      refute grant.update(revoked_at: nil)
      refute grant.reload.update(revoked_at: nil, revoked_by_identifier: nil)
      refute_nil grant.reload.revoked_at
    end
    assert_denied(decide, status: :determined_no, reason: :revoked)
    travel_to(NOW + 1.day) do
      assert_denied(decide, status: :determined_no, reason: :revoked)
    end
  end

  test "a revoked grant and an active grant for the same scope permits via the active one" do
    revoked = grant!(granted_at: GRANTED - 10.days)
    with_tenant(GRANTOR) { revoked.revoke!(by: REVOKER) }
    active = grant!

    decision = decide
    assert_permitted(decision, active)
    refute_equal revoked.id, decision.grant_id
  end

  test "an active grant alongside expired and not-yet-effective grants permits via the active one" do
    travel_to(GRANTED - 90.days) { grant!(granted_at: GRANTED - 60.days, expires_at: NOW - 1.day) }
    grant!(granted_at: NOW + 1.day, expires_at: NOW + 60.days)
    active = grant!
    assert_permitted(decide, active)
  end

  test "mixed revoked and expired grants deny as determined no" do
    revoked = grant!
    with_tenant(GRANTOR) { revoked.revoke!(by: REVOKER) }
    travel_to(GRANTED - 90.days) { grant!(granted_at: GRANTED - 60.days, expires_at: NOW - 1.day) }

    assert_denied(decide, status: :determined_no)
  end

  test "mixed revoked, expired and not-yet-effective grants deny as determined no" do
    revoked = grant!
    with_tenant(GRANTOR) { revoked.revoke!(by: REVOKER) }
    travel_to(GRANTED - 90.days) { grant!(granted_at: GRANTED - 60.days, expires_at: NOW - 1.day) }
    grant!(granted_at: NOW + 1.day, expires_at: NOW + 60.days)

    assert_denied(decide, status: :determined_no)
  end

  # -- scope mismatch ----------------------------------------------------------------

  test "a grant for one purpose does not permit another purpose" do
    grant!(purpose: "medical_care")
    assert_denied(decide(purpose: "benefits_assistance"), status: :determined_no, reason: :no_grant)
    assert_denied(decide(purpose: "coordinated_entry"), status: :determined_no, reason: :no_grant)
  end

  test "a grant to one grantee does not permit another grantee" do
    grant!(grantee_tenant_identifier: GRANTEE)
    assert_denied(
      decide(context: THIRD, grantee_tenant_identifier: THIRD),
      status: :determined_no, reason: :no_grant
    )
  end

  test "a grant for one person does not permit another person" do
    grant!(person_identifier: PERSON)
    assert_denied(decide(person_identifier: PERSON_Y), status: :determined_no, reason: :no_grant)
  end

  test "a grant held by one grantor does not permit a request naming another grantor" do
    grant!(tenant: GRANTOR)
    assert_denied(
      decide(grantor_tenant_identifier: OTHER_GRANTOR),
      status: :determined_no, reason: :no_grant
    )
  end

  test "direction matters: a grant from A to B does not permit B to A" do
    grant!(tenant: GRANTOR, grantee_tenant_identifier: GRANTEE)
    assert_denied(
      decide(context: GRANTOR, grantor_tenant_identifier: GRANTEE, grantee_tenant_identifier: GRANTOR),
      status: :determined_no, reason: :no_grant
    )
  end

  test "a revoked grant for another purpose does not turn a no-grant into revoked" do
    other = grant!(purpose: "benefits_assistance")
    with_tenant(GRANTOR) { other.revoke!(by: REVOKER) }
    assert_denied(decide(purpose: "medical_care"), status: :determined_no, reason: :no_grant)
  end

  # -- tenant context independence ------------------------------------------------------

  test "the answer is the same whatever tenant context is set" do
    grant = grant!
    [ GRANTOR, GRANTEE, THIRD ].each do |context|
      assert_permitted(decide(context: context), grant)
      assert_denied(decide(context: context, purpose: "coordinated_entry"), status: :determined_no, reason: :no_grant)
    end

    with_tenant(GRANTOR) { grant.revoke!(by: REVOKER) }
    [ GRANTOR, GRANTEE, THIRD ].each do |context|
      assert_denied(decide(context: context), status: :determined_no, reason: :revoked)
    end
  end

  test "the tenant context is left as it was" do
    grant!
    with_tenant(THIRD) do
      Corvid::ConsentCheck.call(**request_args)
      assert_equal THIRD, Corvid::TenantContext.current_tenant_identifier
    end
  end

  # -- invalid requests ----------------------------------------------------------------

  test "a nil, blank, non-String or padded argument could not be determined, even with a matching grant" do
    grant = grant!
    assert_permitted(decide, grant)

    bad_values = {
      person_identifier: [ nil, "", "   ", " #{PERSON} ", " #{PERSON}", "#{PERSON} ", "#{PERSON}\n", 5, :per_336_x ],
      grantor_tenant_identifier: [ nil, "", "   ", " #{GRANTOR} ", "#{GRANTOR}\t", 1, :tnt_336_a ],
      grantee_tenant_identifier: [ nil, "", "   ", " #{GRANTEE} ", "#{GRANTEE} ", 2, :tnt_336_b ],
      purpose: [ nil, "", "   ", " medical_care ", "medical_care ", :medical_care, 3 ]
    }
    bad_values.each do |arg, values|
      values.each do |bad|
        decision = nil
        assert_nothing_raised { decision = decide(arg => bad) }
        assert_invalid(decision)
      end
    end
  end

  test "a purpose outside PURPOSES could not be determined" do
    grant!
    [ "marketing", "Medical_Care", "MEDICAL_CARE", "research" ].each do |bad|
      assert_invalid(decide(purpose: bad))
    end
  end

  test "grantor equal to grantee could not be determined" do
    grant!
    assert_invalid(decide(grantee_tenant_identifier: GRANTOR))
    assert_invalid(decide(grantor_tenant_identifier: GRANTEE))
  end

  test "an invalid request never permits even when the context matches the grantor" do
    grant!
    assert_invalid(decide(context: GRANTOR, person_identifier: " #{PERSON} "))
  end

  # -- lookup failure --------------------------------------------------------------------

  test "a failed lookup could not be determined and does not raise" do
    grant!
    raising = ->(*) { raise ActiveRecord::StatementInvalid, "x" }
    decision = nil
    Corvid::ConsentGrant.stub(:unscoped, raising) do
      assert_nothing_raised { decision = decide }
    end
    assert_denied(decision, status: :could_not_determine, reason: :lookup_failed)
  end
end
