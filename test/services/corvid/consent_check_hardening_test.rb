# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# corvid#336 fix round 1: the consent check beyond the spec. A revocation
# covers every grant on the same grantor, grantee, person and purpose that was
# recorded at or before it, identifiers follow the model's one strict rule,
# and the check never raises.
class Corvid::ConsentCheckHardeningTest < ActiveSupport::TestCase
  GRANTOR = "tnt_336_a"
  GRANTEE = "tnt_336_b"
  PERSON = "per_336_x"
  STAFF = "stf_336_rec"
  REVOKER = "stf_336_rev"
  NOW = Time.utc(2026, 6, 15, 12, 0, 0)
  GRANTED = Time.utc(2026, 5, 1, 9, 0, 0)
  EXPIRES = Time.utc(2026, 11, 1, 9, 0, 0)

  BAD_IDENTIFIERS = [ "per\0x", "p\xFF", "\u00A0per", "per\u2003" ].freeze

  setup { travel_to(NOW) }
  teardown { travel_back }

  def grant!(**attrs)
    with_tenant(GRANTOR) do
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

  def revoke(grant)
    with_tenant(GRANTOR) { grant.revoke!(by: REVOKER) }
  end

  def decide(**overrides)
    Corvid::ConsentCheck.call(
      **{
        person_identifier: PERSON,
        grantor_tenant_identifier: GRANTOR,
        grantee_tenant_identifier: GRANTEE,
        purpose: "medical_care"
      }.merge(overrides)
    )
  end

  def assert_revoked(decision)
    refute decision.permitted?
    assert_equal :determined_no, decision.status
    assert_equal :revoked, decision.reason
    assert_nil decision.grant_id
  end

  # -- item 1: one revocation revokes the consent ------------------------------------

  test "a double entry is revoked by revoking either row" do
    first = grant!
    second = grant!
    assert decide.permitted?

    travel_to(NOW + 1.second) do
      revoke(first)
      assert_revoked(decide)
    end
    travel_to(NOW + 1.day) { assert_revoked(decide) }

    Corvid::ConsentGrant.unscoped.delete_all
    first = grant!
    second = grant!
    travel_to(NOW + 1.second) do
      revoke(second)
      assert_revoked(decide)
    end
    refute_nil first.id
  end

  test "a revocation covers a grant on the same scope recorded before it, even an older window" do
    older = travel_to(NOW - 10.days) { grant!(granted_at: GRANTED - 1.day) }
    revoked = grant!
    revoke(revoked)
    refute_nil older.id
    assert_revoked(decide)
  end

  test "a grant recorded after the revocation is a fresh consent and permits" do
    old = grant!
    travel_to(NOW + 1.hour) { revoke(old) }
    travel_to(NOW + 2.hours) do
      fresh = grant!
      decision = decide
      assert decision.permitted?
      assert_equal fresh.id, decision.grant_id
    end
  end

  test "a grant recorded in the same instant as a revocation, and before the revoked row, is denied" do
    earlier = grant!
    later = grant!
    revoke(later)
    refute_nil earlier.id
    assert_revoked(decide)
  end

  test "a revocation on another purpose or person does not cover this grant" do
    grant = grant!
    other_purpose = grant!(purpose: "benefits_assistance")
    other_person = grant!(person_identifier: "per_336_other")
    travel_to(NOW + 1.second) do
      revoke(other_purpose)
      revoke(other_person)
      decision = decide
      assert decision.permitted?
      assert_equal grant.id, decision.grant_id
    end
  end

  test "a row with no created_at cannot be ordered against a revocation and does not permit" do
    rows = [ [ 1, nil, GRANTED, EXPIRES, nil, nil ] ]
    relation = Struct.new(:rows) do
      def where(*) = self
      def order(*) = self
      def pluck(*) = rows
    end.new(rows)
    decision = nil
    Corvid::ConsentGrant.stub(:unscoped, relation) { decision = decide }
    refute decision.permitted?
    assert_equal :could_not_determine, decision.status
    assert_equal :lookup_failed, decision.reason
  end

  # -- item 6: one strict identifier rule ----------------------------------------------

  test "NUL, invalid UTF-8 and Unicode padding in any argument could not be determined" do
    grant!
    %i[person_identifier grantor_tenant_identifier grantee_tenant_identifier purpose].each do |arg|
      BAD_IDENTIFIERS.each do |bad|
        decision = nil
        assert_nothing_raised { decision = decide(arg => bad) }
        refute decision.permitted?
        assert_equal :could_not_determine, decision.status, "#{arg} #{bad.inspect}"
        assert_equal :invalid_request, decision.reason, "#{arg} #{bad.inspect}"
      end
    end
  end

  # -- item 7: the check never raises ------------------------------------------------------

  test "a lookup raising a plain RuntimeError could not be determined and does not raise" do
    grant!
    raising = ->(*) { raise "boom" }
    decision = nil
    Corvid::ConsentGrant.stub(:unscoped, raising) do
      assert_nothing_raised { decision = decide }
    end
    refute decision.permitted?
    assert_equal :could_not_determine, decision.status
    assert_equal :lookup_failed, decision.reason
  end
  # -- fix round 2, item 1: a caller cannot future-date a double entry ------------------

  test "a future-dated created_at is refused, so revoking the sibling covers the double entry" do
    first = grant!
    assert_raises(ActiveRecord::RecordInvalid) { grant!(created_at: NOW + 1.hour) }
    assert_raises(ActiveRecord::RecordInvalid) { grant!(updated_at: NOW + 1.hour) }
    second = grant!
    assert_equal NOW, second.created_at
    travel_to(NOW + 1.second) do
      revoke(first)
      assert_revoked(decide)
    end
    travel_to(NOW + 2.hours) { assert_revoked(decide) }
  end

  test "an invisible character in any argument could not be determined" do
    grant!
    %i[person_identifier grantor_tenant_identifier grantee_tenant_identifier].each do |arg|
      [ "\u200B", "\uFEFF", "\u2028", "\u0085" ].each do |char|
        decision = decide(arg => "x336#{char}y")
        assert_equal :could_not_determine, decision.status, "#{arg} #{char.inspect}"
        assert_equal :invalid_request, decision.reason
      end
    end
  end

  # -- fix round 3, item 1: the query cache cannot hide a fresh revocation --------------

  test "inside the query cache a revocation written past this connection's cache still denies" do
    grant = grant!
    ActiveRecord::Base.cache do
      assert decide.permitted?
      # Written on the raw driver connection, as a commit from another
      # process would be: nothing tells this connection's query cache.
      ActiveRecord::Base.connection.raw_connection.exec_params(
        "UPDATE corvid_consent_grants SET revoked_at = $1, revoked_by_identifier = $2 WHERE id = $3",
        [ NOW.iso8601(6), REVOKER, grant.id ]
      )
      assert ActiveRecord::Base.connection.query_cache_enabled
      assert_revoked(decide)
    end
  end

  # -- fix round 3, item 2: a check instance does not show the person token -------------

  test "a check instance's inspect and to_s carry no person token and new is private" do
    check = Corvid::ConsentCheck.send(
      :new, person: PERSON, grantor: GRANTOR, grantee: GRANTEE, purpose: "medical_care"
    )
    [ check.inspect, check.to_s ].each do |text|
      refute_includes text, PERSON
      refute_includes text, GRANTOR
    end
    assert_raises(NoMethodError) do
      Corvid::ConsentCheck.new(person: PERSON, grantor: GRANTOR, grantee: GRANTEE, purpose: "medical_care")
    end
  end
end
