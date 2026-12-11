# frozen_string_literal: true

require "test_helper"

class Corvid::ClaimSubmissionRecordStatusPollLockTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  TENANT = "tnt_rec_status_poll_lock"
  FACILITY = "fac_rec_status_poll_lock"

  teardown do
    Corvid::ClaimSubmission.unscoped.where(tenant_identifier: TENANT).delete_all
  end

  test "record_status_poll! refuses when row lock holder already recorded paid" do
    claim_id = nil
    claim_for_poll = nil

    with_tenant(TENANT) do
      claim = Corvid::ClaimSubmission.create!(
        tenant_identifier: TENANT,
        facility_identifier: FACILITY,
        patient_identifier: "pt_lock_1",
        claim_type: "professional",
        status: "accepted",
        claim_identifier: "CLM-POLL-LOCK-1",
        billed_amount_cents: 50_000,
        submitted_at: 2.days.ago
      )
      claim_id = claim.id
      claim_for_poll = Corvid::ClaimSubmission.find(claim_id)
    end

    thread_ready = Queue.new
    thread_a = nil
    poll_raised = nil

    thread_a = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        with_tenant(TENANT) do
          ActiveRecord::Base.transaction do
            locked = Corvid::ClaimSubmission.lock.find(claim_id)
            locked.update!(status: "paid", paid_amount_cents: 41_000)
            thread_ready << true
            sleep 0.5
          end
        end
      end
    end

    begin
      assert thread_ready.pop(timeout: 10), "thread A never took the row lock"

      with_tenant(TENANT) do
        poll_raised = assert_raises(ArgumentError) do
          claim_for_poll.record_status_poll!(
            status: "denied",
            last_checked_at: Time.zone.parse("2025-08-02 15:00:00 UTC")
          )
        end
        assert_match(/not awaiting a status poll/, poll_raised.message)
      end

      assert thread_a.join(10), "thread A did not finish within 10 seconds"

      with_tenant(TENANT) do
        row = Corvid::ClaimSubmission.unscoped.where(id: claim_id).pick(:status, :paid_amount_cents)
        assert_equal [ "paid", 41_000 ], row
      end
    ensure
      thread_a&.join(10)
      Corvid::ClaimSubmission.unscoped.where(tenant_identifier: TENANT).delete_all
    end
  end

  test "record_status_poll! issues FOR UPDATE when reading stored poll status" do
    with_tenant(TENANT) do
      claim = Corvid::ClaimSubmission.create!(
        tenant_identifier: TENANT,
        facility_identifier: FACILITY,
        patient_identifier: "pt_lock_sql",
        claim_type: "professional",
        status: "accepted",
        claim_identifier: "CLM-POLL-LOCK-SQL",
        billed_amount_cents: 50_000,
        submitted_at: 2.days.ago
      )

      sql = []
      ActiveSupport::Notifications.subscribed(->(*, payload) { sql << payload[:sql] }, "sql.active_record") do
        claim.record_status_poll!(status: "accepted", last_checked_at: Time.current)
      end

      locked = sql.select { |statement| statement.match?(/FOR\s+UPDATE/i) && statement.match?(/corvid_claim_submissions/i) }
      refute_empty locked, "expected FOR UPDATE on corvid_claim_submissions, got: #{sql.join('; ')}"
    end
  end

  test "record_status_poll! locks and updates corvid_claim_submissions inside one database transaction" do
    with_tenant(TENANT) do
      claim = Corvid::ClaimSubmission.create!(
        tenant_identifier: TENANT,
        facility_identifier: FACILITY,
        patient_identifier: "pt_lock_txn",
        claim_type: "professional",
        status: "accepted",
        claim_identifier: "CLM-POLL-LOCK-TXN",
        billed_amount_cents: 50_000,
        submitted_at: 2.days.ago
      )

      sql = []
      ActiveSupport::Notifications.subscribed(->(*, payload) { sql << payload[:sql] }, "sql.active_record") do
        claim.record_status_poll!(status: "accepted", last_checked_at: Time.zone.parse("2025-08-02 16:00:00 UTC"))
      end

      begin_idx = sql.index { |statement| statement.match?(/\ABEGIN\b/i) }
      for_update_idx = sql.index { |statement| statement.match?(/FOR\s+UPDATE/i) && statement.match?(/corvid_claim_submissions/i) }
      update_idx = sql.index { |statement| statement.match?(/\AUPDATE\b/i) && statement.match?(/corvid_claim_submissions/i) }
      commit_idx = sql.rindex { |statement| statement.match?(/\ACOMMIT\b/i) }

      refute_nil begin_idx, "expected BEGIN in SQL trace: #{sql.join('; ')}"
      refute_nil for_update_idx, "expected FOR UPDATE on corvid_claim_submissions"
      refute_nil update_idx, "expected UPDATE on corvid_claim_submissions"
      refute_nil commit_idx, "expected COMMIT in SQL trace"
      assert_operator begin_idx, :<, for_update_idx
      assert_operator for_update_idx, :<, update_idx
      assert_operator update_idx, :<, commit_idx
    end
  end
end
