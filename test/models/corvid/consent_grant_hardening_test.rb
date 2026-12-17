# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# corvid#336 fix round 1: hardening of the consent grant record beyond the
# spec. Instance-level writes that skip callbacks are refused, the grantor is
# the ambient tenant, identifiers follow one strict rule, the person token is
# filtered app-wide, and revoke! fails toward revoking.
class Corvid::ConsentGrantHardeningTest < ActiveSupport::TestCase
  GRANTOR = "tnt_336_a"
  GRANTEE = "tnt_336_b"
  THIRD = "tnt_336_c"
  PERSON = "per_336_hard"
  STAFF = "stf_336_rec"
  REVOKER = "stf_336_rev"
  NOW = Time.utc(2026, 6, 15, 12, 0, 0)

  # Each refused by the one identifier rule: a NUL byte, invalid UTF-8, and
  # leading or trailing Unicode whitespace.
  BAD_IDENTIFIERS = [ "per\0x", "p\xFF", "\u00A0per", "per\u2003" ].freeze

  setup { travel_to(NOW) }
  teardown { travel_back }

  def build_grant(**attrs)
    Corvid::ConsentGrant.new(
      {
        person_identifier: PERSON,
        grantee_tenant_identifier: GRANTEE,
        purpose: "medical_care",
        granted_at: NOW - 1.day,
        expires_at: NOW + 30.days,
        recorded_by_identifier: STAFF
      }.merge(attrs)
    )
  end

  def raw_row(overrides = {})
    {
      tenant_identifier: GRANTOR,
      person_identifier: PERSON,
      grantee_tenant_identifier: GRANTEE,
      purpose: "medical_care",
      granted_at: NOW - 1.day,
      expires_at: NOW + 30.days,
      recorded_by_identifier: STAFF
    }.merge(overrides)
  end

  def stored_row(id)
    Corvid::ConsentGrant.unscoped.find(id).attributes
  end

  def check
    Corvid::ConsentCheck.call(
      person_identifier: PERSON, grantor_tenant_identifier: GRANTOR,
      grantee_tenant_identifier: GRANTEE, purpose: "medical_care"
    )
  end

  # -- item 2: instance writes that skip the model -------------------------------

  test "instance writes that skip callbacks raise ReadOnlyRecord and write nothing" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      before = stored_row(grant.id)
      writes = {
        update_column: -> { grant.update_column(:purpose, "benefits_assistance") },
        update_columns: -> { grant.update_columns(revoked_at: nil, purpose: "benefits_assistance") },
        delete: -> { grant.delete },
        increment!: -> { grant.increment!(:id) },
        decrement!: -> { grant.decrement!(:id) },
        toggle!: -> { grant.toggle!(:purpose) },
        touch: -> { grant.touch },
        touch_column: -> { grant.touch(:revoked_at) }
      }
      writes.each do |name, write|
        assert_raises(ActiveRecord::ReadOnlyRecord, "#{name} should be refused") { write.call }
        assert_equal before, stored_row(grant.id), "#{name} should not change the row"
        grant.reload
      end
      refute grant.destroy
      assert Corvid::ConsentGrant.unscoped.exists?(grant.id)
    end
  end

  # -- item 3: the grantor is the ambient tenant ------------------------------------

  test "a grant cannot be recorded for a tenant other than the ambient one" do
    with_tenant(GRANTEE) do
      grant = build_grant(tenant_identifier: GRANTOR, grantee_tenant_identifier: THIRD)
      refute grant.save
      assert grant.errors[:tenant_identifier].any?
    end
    with_tenant(THIRD) do
      grant = build_grant(tenant_identifier: GRANTOR)
      refute grant.save
      assert grant.errors[:tenant_identifier].any?
    end
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  test "a grant cannot be recorded with no tenant context" do
    # Building one needs a context (the default scope raises without it), so
    # build under the grantor and save after the context is gone.
    grant = with_tenant(GRANTOR) { build_grant(tenant_identifier: GRANTOR) }
    assert_nil Corvid::TenantContext.current_tenant_identifier
    saved = nil
    assert_nothing_raised { saved = grant.save }
    assert_equal false, saved
    assert grant.errors[:tenant_identifier].any?
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  test "an explicit tenant equal to the ambient tenant is accepted" do
    with_tenant(GRANTOR) do
      assert build_grant(tenant_identifier: GRANTOR).save
    end
  end

  test "tenant_identifier is refused, not coerced, when a Symbol or padded" do
    with_tenant(GRANTOR) do
      [ :tnt_336_a, " #{GRANTOR}", "#{GRANTOR} ", "#{GRANTOR}\u00A0" ].each do |bad|
        grant = build_grant(tenant_identifier: bad)
        refute grant.save, "tenant #{bad.inspect} should be refused"
        assert grant.errors[:tenant_identifier].any?
      end
    end
    with_tenant(" #{GRANTOR}") do
      grant = build_grant
      refute grant.save
      assert grant.errors[:tenant_identifier].any?
    end
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  # -- item 4: the person token is filtered app-wide -------------------------------

  test "ActiveRecord::Base.filter_attributes includes person_identifier" do
    assert_includes ActiveRecord::Base.filter_attributes.map(&:to_s), "person_identifier"
  end

  # -- item 5: revoke! fails toward revoking ----------------------------------------

  test "revoke! revokes a stored row that fails an unrelated validation" do
    with_tenant(GRANTOR) do
      Corvid::ConsentGrant.insert_all([ raw_row(recorded_by_identifier: " stf_336_pad ") ])
      grant = Corvid::ConsentGrant.find_by!(person_identifier: PERSON)
      refute grant.valid?
      assert check.permitted?

      grant.revoke!(by: REVOKER)

      grant.reload
      assert_equal NOW, grant.revoked_at
      assert_equal REVOKER, grant.revoked_by_identifier
      assert_equal " stf_336_pad ", grant.recorded_by_identifier
    end
    decision = check
    refute decision.permitted?
    assert_equal :revoked, decision.reason
  end

  test "revoke! leaves revoked? false when the save raises" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      failing = ->(*) { raise ActiveRecord::StatementInvalid, "x" }
      grant.stub(:save!, failing) do
        assert_raises(ActiveRecord::StatementInvalid) { grant.revoke!(by: REVOKER) }
      end
      refute grant.revoked?
      assert_nil grant.revoked_at
      assert_nil grant.revoked_by_identifier
      assert_nil grant.reload.revoked_at
    end
    assert check.permitted?
  end

  # -- item 6: one strict identifier rule --------------------------------------------

  test "identifier columns refuse NUL, invalid UTF-8 and Unicode padding without raising" do
    with_tenant(GRANTOR) do
      %i[person_identifier grantee_tenant_identifier recorded_by_identifier].each do |attr|
        BAD_IDENTIFIERS.each do |bad|
          grant = build_grant(attr => bad)
          saved = nil
          assert_nothing_raised { saved = grant.save }
          assert_equal false, saved, "#{attr} #{bad.inspect} should be refused"
          assert grant.errors[attr].any?, "#{attr} #{bad.inspect} should have an error"
        end
      end
      BAD_IDENTIFIERS.each do |bad|
        grant = build_grant(tenant_identifier: bad)
        saved = nil
        assert_nothing_raised { saved = grant.save }
        assert_equal false, saved, "tenant #{bad.inspect} should be refused"
        assert grant.errors[:tenant_identifier].any?
      end
    end
    assert_equal 0, Corvid::ConsentGrant.unscoped.count
  end

  test "an identifier may contain inner spaces but not control characters" do
    with_tenant(GRANTOR) do
      assert build_grant(person_identifier: "per 336 inner").save
      refute build_grant(person_identifier: "per\t336").save
    end
  end

  test "revoke! refuses NUL, invalid UTF-8 and Unicode padding in by: with ArgumentError" do
    with_tenant(GRANTOR) do
      grant = build_grant.tap(&:save!)
      BAD_IDENTIFIERS.each do |bad|
        assert_raises(ArgumentError, "by: #{bad.inspect} should raise") { grant.revoke!(by: bad) }
        refute grant.revoked?
        assert_nil grant.reload.revoked_at
      end
    end
  end
end
