# frozen_string_literal: true

require "test_helper"

# #1145 (part of #328), owner decision option 2: the known gap is kept as a
# documented, skipped reproduction that names its follow-up, #1155.
class Corvid::AlternateResourcePolicyLateCommitTest < ActiveSupport::TestCase
  # A second connection must see committed rows, so no wrapping transaction.
  self.use_transactional_tests = false

  TENANT = "tnt_arp_late_commit"
  DOS = Date.new(2025, 6, 15)

  teardown do
    Corvid::AlternateResourcePolicy.unscoped.where(tenant_identifier: TENANT).delete_all
  end

  # #1155, "AlternateResourcePolicy resolve should be stable against policy
  # writes that commit after its as_of".
  #
  # Recorded moments are the database clock when the write statement runs,
  # not when it commits. Reproduction with two connections:
  #   1. policy k1 is committed and in force on DOS;
  #   2. another connection opens a transaction and inserts k2 (also in force
  #      on DOS), which records created_at now but is not yet visible;
  #   3. as_of is read after k2's insert; resolve sees only k1 -> :resolved;
  #   4. k2 commits. Its created_at is before as_of, so resolve at the same
  #      as_of now finds two policies -> :ambiguous. The decision made at
  #      step 3 changes after the fact.
  # Un-skip to see the defect; #1155 should make the final assertion hold.
  test "a policy that commits after as_of does not change resolve at that as_of" do
    skip "#1155: a policy write that commits after as_of can still change resolve at that as_of (owner decision on #1145, option 2)"

    k1 = Corvid::TenantContext.with_tenant(TENANT) do
      Corvid::AlternateResourcePolicy.create!(
        policy_key: "k1", version: 1, rule_type: "payer_of_last_resort", effective_on: Date.new(2025, 1, 1)
      )
    end
    # Uncached: an identical query on this connection must not be answered
    # from the query cache, or the second resolve would not read the database.
    resolve_now = lambda do |as_of|
      Corvid::AlternateResourcePolicy.uncached do
        Corvid::TenantContext.with_tenant(TENANT) do
          Corvid::AlternateResourcePolicy.resolve(tenant_identifier: TENANT, date_of_service: DOS, as_of: as_of)
        end
      end
    end

    inserted = Queue.new
    release = Queue.new
    failure = nil
    writer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Corvid::AlternateResourcePolicy.transaction do
          Corvid::TenantContext.with_tenant(TENANT) do
            Corvid::AlternateResourcePolicy.create!(
              policy_key: "k2", version: 1, rule_type: "payer_of_last_resort", effective_on: Date.new(2025, 1, 1)
            )
          end
          inserted << :inserted
          release.pop
        end
      end
    rescue => e
      failure = e
    ensure
      inserted << :done
    end

    begin
      assert_equal :inserted, inserted.pop, "the second connection must insert k2: #{failure.inspect}"
      as_of = database_now

      before = resolve_now.call(as_of)
      assert_equal :resolved, before.status
      assert_equal k1, before.policy
    ensure
      release << :commit
      writer.join(10) || writer.kill
    end
    assert_nil failure, "the second connection failed: #{failure.inspect}"

    after = resolve_now.call(as_of)
    assert_equal :resolved, after.status, "k2 committed after #{as_of} and must not change the decision at that as_of"
    assert_equal k1, after.policy
  end
end
