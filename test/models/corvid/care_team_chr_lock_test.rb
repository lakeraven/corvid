# frozen_string_literal: true

require "test_helper"

# Issue #904 (PR #1102), round 2: the row lock that
# add_community_health_representative! takes on the team must not deadlock
# against the foreign key from corvid_care_team_members, and must still hold
# off a concurrent tenant re-save or delete of the team row until commit.
#
# Each test uses real, separately committed transactions on two database
# connections, so transactional tests are off and every committed row is
# deleted again (members, then the team) in teardown.
class Corvid::CareTeamChrLockTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  TENANT = "tnt_chr_lock_a"
  OTHER_TENANT = "tnt_chr_lock_b"
  CHR = "community_health_representative"
  THREAD_JOIN_SECONDS = 20
  WAIT_SECONDS = 10

  setup do
    @team_ids = []
  end

  teardown do
    delete_committed_rows!
  end

  # --- helpers ---------------------------------------------------------------

  def create_committed_team!(name)
    team = with_tenant(TENANT) do
      Corvid::CareTeam.create!(name: name, facility_identifier: "fac_chr_lock_a")
    end
    @team_ids << team.id
    team
  end

  def delete_committed_rows!
    return if @team_ids.blank?

    Corvid::CareTeamMember.unscoped.where(care_team_id: @team_ids).delete_all
    Corvid::CareTeam.unscoped.where(id: @team_ids).delete_all
  end

  # Runs the block in a new thread on its own pooled connection, inside a
  # transaction with a bounded lock wait. Returns the thread; its value is
  # { pid:, result:, error: }.
  def in_locked_transaction_thread(name, &block)
    Thread.new do
      Thread.current.name = name
      outcome = { pid: nil, result: nil, error: nil }
      begin
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          outcome[:pid] = conn.select_value("SELECT pg_backend_pid()")
          Corvid::TenantContext.with_tenant(TENANT) do
            ActiveRecord::Base.transaction do
              conn.execute("SET LOCAL lock_timeout = '5s'")
              outcome[:result] = block.call(conn, outcome[:pid])
            end
          end
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome[:error] = e
      end
      outcome
    end
  end

  def pop_with_timeout(queue, label)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + WAIT_SECONDS
    loop do
      return queue.pop(true)
    rescue ThreadError
      flunk "timed out waiting for #{label}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
  end

  # True once the backend with this pid is waiting on a lock it has not been
  # granted, read from a connection of its own.
  def backend_waiting_on_lock?(pid)
    ActiveRecord::Base.connection_pool.with_connection do |conn|
      conn.select_value(
        "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE pid = #{Integer(pid)} AND NOT granted)"
      )
    end
  end

  def join_and_value(thread)
    joined = thread.join(THREAD_JOIN_SECONDS)
    flunk "thread #{thread.name} did not finish within #{THREAD_JOIN_SECONDS}s" unless joined
    thread.value
  end

  def describe_error(outcome)
    e = outcome[:error]
    e && "#{e.class}: #{e.message.lines.first&.strip}"
  end

  def persisted_tenant(team_id)
    Corvid::CareTeam.unscoped.where(id: team_id).pick(:tenant_identifier)
  end

  # --- a. no deadlock against the members foreign key ------------------------

  test "two transactions that each insert a member then add a CHR to the same team both complete without deadlock" do
    team = create_committed_team!("Team CHR Lock Deadlock")

    a_inserted = Queue.new
    b_inserted = Queue.new
    a_calling = Queue.new
    a_state = { pid: nil, finished: false }

    thread_a = in_locked_transaction_thread("chr-lock-a") do |_conn, pid|
      a_state[:pid] = pid
      local = Corvid::CareTeam.find(team.id)
      local.add_member!(role: "PCP", practitioner_identifier: "pr_chr_lock_a1")
      a_inserted << true
      pop_with_timeout(b_inserted, "B's member insert")
      a_calling << true
      begin
        local.add_community_health_representative!(practitioner_identifier: "pr_chr_lock_a2")
      ensure
        a_state[:finished] = true
      end
    end

    thread_b = in_locked_transaction_thread("chr-lock-b") do |_conn, _pid|
      local = Corvid::CareTeam.find(team.id)
      pop_with_timeout(a_inserted, "A's member insert")
      local.add_member!(role: "PCP", practitioner_identifier: "pr_chr_lock_b1")
      b_inserted << true
      pop_with_timeout(a_calling, "A to call add_community_health_representative!")
      # B calls second: once A is blocked on a lock, or A's call has returned
      # (a lock that does not conflict with the FK's KEY SHARE), or after a
      # bounded wait.
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + WAIT_SECONDS
      until a_state[:finished] || backend_waiting_on_lock?(a_state[:pid]) ||
            Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.02
      end
      local.add_community_health_representative!(practitioner_identifier: "pr_chr_lock_b2")
    end

    a = join_and_value(thread_a)
    b = join_and_value(thread_b)

    assert_nil a[:error], "transaction A raised #{describe_error(a)}"
    assert_nil b[:error], "transaction B raised #{describe_error(b)}"

    chrs = Corvid::CareTeamMember.unscoped
      .where(care_team_id: team.id, role: CHR)
      .pluck(:practitioner_identifier).sort
    assert_equal %w[pr_chr_lock_a2 pr_chr_lock_b2], chrs
    assert_equal 4, Corvid::CareTeamMember.unscoped.where(care_team_id: team.id).count
  end

  # --- b, c. the lock still holds off a tenant re-save or delete ---------------

  # Holds add_community_health_representative! open (uncommitted) on its own
  # connection, runs the block on the test's connection, then lets the holder
  # finish and commit. Returns the holder's outcome.
  #
  # pause: :after_add  - the CHR member has been inserted, not yet committed.
  # pause: :before_insert - the guard has read (and locked) the team row, but
  #   the member insert has not run, so no foreign-key lock on the team row
  #   exists yet; only the guard's own lock can hold off the probe.
  def while_chr_add_is_held_open(team, pause: :after_add)
    held = Queue.new
    release = Queue.new

    holder = in_locked_transaction_thread("chr-lock-holder") do |_conn, _pid|
      local = Corvid::CareTeam.find(team.id)
      if pause == :before_insert
        local.define_singleton_method(:add_member!) do |**kwargs|
          held << true
          release.pop
          super(**kwargs)
        end
      end
      local.add_community_health_representative!(practitioner_identifier: "pr_chr_lock_h1")
      if pause == :after_add
        held << true
        release.pop
      end
    end

    begin
      pop_with_timeout(held, "the holder to reach #{pause}")
      yield
    ensure
      release << true
    end

    join_and_value(holder)
  end

  def run_with_short_lock_timeout(sql, binds)
    ActiveRecord::Base.transaction do
      conn = ActiveRecord::Base.connection
      conn.execute("SET LOCAL lock_timeout = '500ms'")
      conn.exec_query(sql, "chr lock probe", binds)
    end
  end

  test "an uncommitted CHR add blocks a concurrent tenant re-save of the team row until commit" do
    team = create_committed_team!("Team CHR Lock Resave")

    holder = while_chr_add_is_held_open(team) do
      assert_raises(ActiveRecord::LockWaitTimeout) do
        run_with_short_lock_timeout(
          "UPDATE corvid_care_teams SET tenant_identifier = $1 WHERE id = $2",
          [ OTHER_TENANT, team.id ]
        )
      end
    end

    assert_nil holder[:error], "holder raised #{describe_error(holder)}"
    assert_equal TENANT, persisted_tenant(team.id)
    assert_equal [ "pr_chr_lock_h1" ],
      Corvid::CareTeamMember.unscoped.where(care_team_id: team.id, role: CHR).pluck(:practitioner_identifier)
  end

  test "an uncommitted CHR add blocks a concurrent delete of the team row until commit" do
    team = create_committed_team!("Team CHR Lock Delete")

    holder = while_chr_add_is_held_open(team) do
      assert_raises(ActiveRecord::LockWaitTimeout) do
        run_with_short_lock_timeout("DELETE FROM corvid_care_teams WHERE id = $1", [ team.id ])
      end
    end

    assert_nil holder[:error], "holder raised #{describe_error(holder)}"
    assert_equal TENANT, persisted_tenant(team.id)
    assert_equal [ "pr_chr_lock_h1" ],
      Corvid::CareTeamMember.unscoped.where(care_team_id: team.id, role: CHR).pluck(:practitioner_identifier)
  end

  test "a CHR add paused between its guard read and its insert blocks a concurrent tenant re-save of the team row" do
    team = create_committed_team!("Team CHR Lock Resave Gap")

    holder = while_chr_add_is_held_open(team, pause: :before_insert) do
      assert_raises(ActiveRecord::LockWaitTimeout) do
        run_with_short_lock_timeout(
          "UPDATE corvid_care_teams SET tenant_identifier = $1 WHERE id = $2",
          [ OTHER_TENANT, team.id ]
        )
      end
    end

    assert_nil holder[:error], "holder raised #{describe_error(holder)}"
    assert_equal TENANT, persisted_tenant(team.id)
    assert_equal [ "pr_chr_lock_h1" ],
      Corvid::CareTeamMember.unscoped.where(care_team_id: team.id, role: CHR).pluck(:practitioner_identifier)
  end

  test "a CHR add paused between its guard read and its insert blocks a concurrent delete of the team row" do
    team = create_committed_team!("Team CHR Lock Delete Gap")

    holder = while_chr_add_is_held_open(team, pause: :before_insert) do
      assert_raises(ActiveRecord::LockWaitTimeout) do
        run_with_short_lock_timeout("DELETE FROM corvid_care_teams WHERE id = $1", [ team.id ])
      end
    end

    assert_nil holder[:error], "holder raised #{describe_error(holder)}"
    assert_equal TENANT, persisted_tenant(team.id)
    assert_equal [ "pr_chr_lock_h1" ],
      Corvid::CareTeamMember.unscoped.where(care_team_id: team.id, role: CHR).pluck(:practitioner_identifier)
  end

  # --- d. the outer transaction rolls the membership row back ---------------

  class SyntheticFailureAfterChrInsert < StandardError; end

  # add_member! has a transaction of its own, so a failure raised inside it
  # rolls back with or without add_community_health_representative!'s outer
  # wrapper. A failure raised after add_member! has inserted and returned the
  # member, but before the outer block returns, rolls the row back only
  # because of that outer wrapper.
  test "a failure raised after the CHR add's lock and insert rolls back the membership row" do
    team = create_committed_team!("Team CHR Lock Rollback")
    before = Corvid::CareTeam.unscoped.where(id: team.id).pick(:tenant_identifier, :name, :updated_at)
    probe = nil

    with_tenant(TENANT) do
      team.define_singleton_method(:add_member!) do |**kwargs|
        member = super(**kwargs)
        # While the guard lock is still held, a second connection cannot take
        # the same row lock.
        probe = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |conn|
            conn.transaction do
              conn.exec_query(
                "SELECT id FROM corvid_care_teams WHERE id = $1 FOR NO KEY UPDATE NOWAIT",
                "chr lock nowait probe", [ team.id ]
              )
            end
            nil
          rescue ActiveRecord::LockWaitTimeout, ActiveRecord::StatementInvalid => e
            e
          end
        end
        probe.join(THREAD_JOIN_SECONDS)
        raise SyntheticFailureAfterChrInsert, "synthetic failure after insert of member #{member.id}"
      end

      assert_raises(SyntheticFailureAfterChrInsert) do
        team.add_community_health_representative!(practitioner_identifier: "pr_chr_lock_rb_001")
      end
    end

    assert_equal 0, Corvid::CareTeamMember.unscoped.where(care_team_id: team.id).count
    assert_equal 0, Corvid::CareTeamMember.unscoped.where(practitioner_identifier: "pr_chr_lock_rb_001").count

    refute probe.alive?, "the lock probe thread did not finish within #{THREAD_JOIN_SECONDS}s"
    probe_error = probe.value
    assert_kind_of ActiveRecord::LockWaitTimeout, probe_error,
      "expected the NOWAIT probe to find the team row locked, got #{probe_error.inspect}"
    assert_equal before, Corvid::CareTeam.unscoped.where(id: team.id).pick(:tenant_identifier, :name, :updated_at)
    assert_equal TENANT, persisted_tenant(team.id)
  end
end
