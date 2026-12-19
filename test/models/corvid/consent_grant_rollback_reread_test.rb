# frozen_string_literal: true

require "test_helper"

# corvid#336: the re-read that rolledback! makes after a rollback must not
# swallow a database failure while a transaction is still open. PostgreSQL
# aborts the enclosing transaction on that failure, so its COMMIT silently
# becomes a ROLLBACK and the revocation is lost with nobody told. Owner's
# ruling: while a transaction is open a failed re-read raises, so the caller
# learns the revocation did not stick; only after a full rollback, with no
# transaction open and nothing pending, is the error swallowed.
#
# Non-transactional on purpose: the test's own wrapping transaction would
# otherwise hide what the outer COMMIT really does.
class Corvid::ConsentGrantRollbackRereadTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  GRANTOR = "tnt_336_a"
  GRANTEE = "tnt_336_b"
  PERSON = "per_336_reread"
  STAFF = "stf_336_rec"
  REVOKER = "stf_336_rev"
  NOW = Time.utc(2026, 6, 15, 12, 0, 0)

  setup do
    Corvid::ConsentGrant.unscoped.delete_all
    travel_to(NOW)
  end

  teardown do
    travel_back
    Corvid::ConsentGrant.unscoped.delete_all
  end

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

  def stored_grant
    with_tenant(GRANTOR) { build_grant.tap(&:save!) }
  end

  def stored_revoked_at(grant)
    Corvid::ConsentGrant.unscoped.where(id: grant.id).pick(:revoked_at)
  end

  def check
    Corvid::ConsentCheck.call(
      person_identifier: PERSON, grantor_tenant_identifier: GRANTOR,
      grantee_tenant_identifier: GRANTEE, purpose: "medical_care"
    )
  end

  # Makes every re-read of this one instance fail at the database first
  # (SELECT 1/0), then run the real re-read. Scoped to the instance and
  # always removed afterwards.
  def with_failing_reread(grant)
    original = Corvid::ConsentGrant.instance_method(:stored_revocation_change)
    grant.define_singleton_method(:stored_revocation_change) do
      self.class.connection.execute("SELECT 1/0")
      original.bind(self).call
    end
    yield
  ensure
    grant.singleton_class.send(:remove_method, :stored_revocation_change) if
      grant.singleton_class.method_defined?(:stored_revocation_change, false) ||
      grant.singleton_class.private_method_defined?(:stored_revocation_change, false)
  end

  # revoke!, then a refused save! in a savepoint that the caller rescues.
  def revoke_then_refused_save_in_savepoint(grant)
    Corvid::ConsentGrant.transaction do
      grant.revoke!(by: REVOKER)
      begin
        Corvid::ConsentGrant.transaction(requires_new: true) { grant.save! }
      rescue ActiveRecord::RecordNotSaved
        nil
      end
    end
  end

  test "a failed re-read inside an open transaction raises to the caller" do
    grant = stored_grant
    assert check.permitted?

    with_failing_reread(grant) do
      with_tenant(GRANTOR) do
        assert_raises(ActiveRecord::StatementInvalid) do
          revoke_then_refused_save_in_savepoint(grant)
        end
      end
    end

    refute Corvid::ConsentGrant.connection.transaction_open?
    assert_nil stored_revoked_at(grant), "the database rolled the revocation back"
    assert check.permitted?, "the check reports the stored state: nothing was revoked"
  end

  test "the caller's outer transaction does not return normally when the re-read fails" do
    grant = stored_grant
    returned_normally = false

    with_failing_reread(grant) do
      with_tenant(GRANTOR) do
        assert_raises(StandardError) do
          revoke_then_refused_save_in_savepoint(grant)
          returned_normally = true
        end
      end
    end

    refute returned_normally, "a lost revocation must not look like a committed one"
  end

  test "a failed re-read after a full rollback with no transaction open is swallowed" do
    grant = stored_grant

    with_failing_reread(grant) do
      with_tenant(GRANTOR) do
        assert_nothing_raised do
          Corvid::ConsentGrant.transaction do
            grant.revoke!(by: REVOKER)
            raise ActiveRecord::Rollback
          end
        end
      end
    end

    refute Corvid::ConsentGrant.connection.transaction_open?
    assert_nil stored_revoked_at(grant)
    assert check.permitted?
  end

  test "without a failure the refused save in a savepoint commits the revocation cleanly" do
    grant = stored_grant

    with_tenant(GRANTOR) do
      assert_nothing_raised { revoke_then_refused_save_in_savepoint(grant) }
    end

    refute Corvid::ConsentGrant.connection.transaction_open?
    assert grant.revoked?
    assert_equal NOW, stored_revoked_at(grant)
    decision = check
    refute decision.permitted?
    assert_equal :revoked, decision.reason
  end
end
