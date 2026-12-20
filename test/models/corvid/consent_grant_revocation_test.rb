# frozen_string_literal: true

require "test_helper"

# corvid#336: revocation details beyond the spec. revoke! re-reads the row
# under a lock, so a stale copy cannot revoke a second time or overwrite the
# first revocation, and the database refuses a half-revoked row.
class Corvid::ConsentGrantRevocationTest < ActiveSupport::TestCase
  GRANTOR = "tnt_336_a"
  GRANTEE = "tnt_336_b"
  STAFF = "stf_336_rec"
  NOW = Time.utc(2026, 6, 15, 12, 0, 0)

  setup { travel_to(NOW) }
  teardown { travel_back }

  def record
    Corvid::ConsentGrant.create!(
      person_identifier: "per_336_rev",
      grantee_tenant_identifier: GRANTEE,
      purpose: "medical_care",
      granted_at: NOW - 1.day,
      expires_at: NOW + 30.days,
      recorded_by_identifier: STAFF
    )
  end

  def raw_row(overrides = {})
    {
      tenant_identifier: GRANTOR,
      person_identifier: "per_336_raw",
      grantee_tenant_identifier: GRANTEE,
      purpose: "medical_care",
      granted_at: NOW - 1.day,
      expires_at: NOW + 30.days,
      recorded_by_identifier: STAFF
    }.merge(overrides)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  test "a stale copy loaded before the first revoke cannot revoke again" do
    with_tenant(GRANTOR) do
      grant = record
      stale = Corvid::ConsentGrant.find(grant.id)
      grant.revoke!(by: "stf_336_first")

      travel_to(NOW + 1.hour) do
        assert_raises(Corvid::ConsentGrant::AlreadyRevokedError) { stale.revoke!(by: "stf_336_second") }
      end
      grant.reload
      assert_equal NOW, grant.revoked_at
      assert_equal "stf_336_first", grant.revoked_by_identifier
    end
  end

  test "revoke! refuses to carry an unsaved edit along with the revocation" do
    with_tenant(GRANTOR) do
      grant = record
      grant.purpose = "benefits_assistance"
      assert_raises(RuntimeError) { grant.revoke!(by: "stf_336_rev") }
      grant = Corvid::ConsentGrant.find(grant.id)
      assert_nil grant.revoked_at
      assert_equal "medical_care", grant.purpose
    end
  end

  test "revoked? is true when either revocation column is set" do
    with_tenant(GRANTOR) do
      grant = Corvid::ConsentGrant.new
      refute grant.revoked?
      grant.revoked_by_identifier = "stf_336_rev"
      assert grant.revoked?
    end
  end

  test "database refuses a half-revoked row or a blank revoker" do
    with_tenant(GRANTOR) do
      assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(revoked_at: NOW) ]) }
      assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(revoked_by_identifier: "stf_336_rev") ]) }
      assert_db_rejects { Corvid::ConsentGrant.insert_all([ raw_row(revoked_at: NOW, revoked_by_identifier: "  ") ]) }
      Corvid::ConsentGrant.insert_all([ raw_row(revoked_at: NOW, revoked_by_identifier: "stf_336_rev") ])
      assert_equal 1, Corvid::ConsentGrant.count
    end
  end

  test "a revoked row found by the check denies as revoked whatever its revoked_at" do
    with_tenant(GRANTOR) do
      Corvid::ConsentGrant.insert_all([ raw_row(person_identifier: "per_336_future", revoked_at: NOW + 1.year,
                                                revoked_by_identifier: "stf_336_rev") ])
    end
    decision = Corvid::ConsentCheck.call(
      person_identifier: "per_336_future", grantor_tenant_identifier: GRANTOR,
      grantee_tenant_identifier: GRANTEE, purpose: "medical_care"
    )
    refute decision.permitted?
    assert_equal :determined_no, decision.status
    assert_equal :revoked, decision.reason
  end
end
