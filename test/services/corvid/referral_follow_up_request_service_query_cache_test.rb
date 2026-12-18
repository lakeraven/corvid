# frozen_string_literal: true

require "test_helper"

# corvid#960, review claim: the re-check in
# ReferralFollowUpRequestService#create_request repeats the first care-team
# check with identical SQL and binds. With the query cache on (a web request
# or the executor), that repeat can be answered from the cache, so a change
# committed by ANOTHER database connection while the codes were being stored
# would not be seen. Writes on the same connection clear the cache, so the
# same-connection re-check tests in referral_follow_up_request_service_test.rb
# cannot reproduce this. These tests run submit inside
# ActiveRecord::Base.cache and commit the change from a separate thread on its
# own connection during the first vault store.
class Corvid::ReferralFollowUpRequestServiceQueryCacheTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  TENANT = "tnt_960_qc"
  FACILITY = "fac_960_qc"
  REFERRAL_ID = "ref_960_qc_a"
  PROVIDER = "pr_960_qc"
  OTHER_PROVIDER = "pr_960_qc_other"
  STAFF = "staff_960_qc"
  PATIENT = "pt_960_qc_a"
  OTHER_PATIENT = "pt_960_qc_b"
  T0 = Time.utc(2026, 3, 2, 15, 0, 0)
  THREAD_TIMEOUT = 15

  setup do
    @adapter_singletons = Corvid.adapter.singleton_methods(false)
  end

  teardown do
    Corvid.configuration.vault_text_gateway = nil
    (Corvid.adapter.singleton_methods(false) - @adapter_singletons).each do |name|
      Corvid.adapter.singleton_class.send(:remove_method, name)
    end
    delete_tenant_rows!
  end

  # -- fixtures ---------------------------------------------------------------

  def build_team(members: [ PROVIDER ], status: "active")
    with_tenant(TENANT) do
      team = Corvid::CareTeam.create!(name: "Team 960 qc #{SecureRandom.hex(3)}", facility_identifier: FACILITY,
                                      status: status)
      members.each do |id|
        team.add_member!(role: "treating_provider", practitioner_identifier: id)
      end
      team
    end
  end

  def build_case(team, patient: PATIENT)
    with_tenant(TENANT) do
      Corvid::Case.create!(patient_identifier: patient, facility_identifier: FACILITY, care_team_id: team&.id)
    end
  end

  def build_referral(team: build_team)
    kase = build_case(team)
    with_tenant(TENANT) do
      Corvid::PrcReferral.create!(case: kase, referral_identifier: REFERRAL_ID, facility_identifier: FACILITY,
                                  status: "draft")
    end
  end

  def service
    Corvid::ReferralFollowUpRequestService.new(tenant: TENANT)
  end

  def valid_args
    { referral_identifier: REFERRAL_ID, provider_identifier: PROVIDER, entered_by_identifier: STAFF,
      service_codes: [ "99214" ], diagnosis_codes: [ "C50.911" ], urgency: "urgent", submitted_at: T0 }
  end

  def stored_count
    Corvid::ReferralFollowUpRequest.unscoped.where(tenant_identifier: TENANT).count
  end

  def assert_outcome(result, outcome, reason)
    assert_kind_of Corvid::ReferralFollowUpRequestService::Result, result
    assert_equal outcome, result.outcome, "outcome (reason was #{result.reason.inspect})"
    assert_equal reason, result.reason
    assert_nil result.request, "no request is returned unless submitted"
    assert_equal 0, committed { stored_count }, "no row is written for #{outcome}/#{reason}"
  end

  # Records every vault store, then stores. The optional block runs before
  # each store with the call number.
  def count_store_calls(&before)
    calls = []
    adapter = Corvid.adapter
    original = adapter.method(:store_text)
    adapter.define_singleton_method(:store_text) do |case_token:, kind:, text:|
      calls << { case_token: case_token, kind: kind, text: text }
      before&.call(calls.size)
      original.call(case_token: case_token, kind: kind, text: text)
    end
    calls
  end

  # Runs the block on a separate thread with its own pooled connection, so
  # its writes are committed by another database session. Raises if the
  # thread does not finish or raised, and returns the other session's pid.
  def commit_through_other_connection(&change)
    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '3s'")
        begin
          change.call
          conn.select_value("SELECT pg_backend_pid()")
        ensure
          conn.execute("RESET lock_timeout")
        end
      end
    end
    raise "other-connection thread did not finish within #{THREAD_TIMEOUT}s" unless worker.join(THREAD_TIMEOUT)

    worker.value
  end

  # Submits with the query cache on for the main connection, committing
  # `change` through another connection on the first vault store. Returns
  # the result and what the store hook observed.
  def submit_with_cache_and_concurrent_change(&change)
    observed = {}
    count_store_calls do |n|
      next unless n == 1

      conn = ActiveRecord::Base.connection
      observed[:query_cache_enabled] = conn.query_cache_enabled
      observed[:main_pid] = conn.select_value("SELECT pg_backend_pid()")
      observed[:other_pid] = commit_through_other_connection(&change) if change
    end
    result = ActiveRecord::Base.cache { service.submit(**valid_args) }
    [ result, observed ]
  end

  def assert_other_connection(observed)
    assert observed[:query_cache_enabled], "fixture: the query cache must be on during submit"
    refute_nil observed[:other_pid], "fixture: the change must run on another connection"
    refute_equal observed[:main_pid], observed[:other_pid], "fixture: the change must use another Postgres session"
  end

  # Reads from the main connection bypassing the query cache, so a fixture
  # check sees what is committed rather than a cached answer.
  def committed(&) = ActiveRecord::Base.uncached(&)

  def delete_tenant_rows!
    referral_ids = Corvid::PrcReferral.unscoped.where(tenant_identifier: TENANT).pluck(:id)
    case_ids = Corvid::Case.unscoped.where(tenant_identifier: TENANT).pluck(:id)
    team_ids = Corvid::CareTeam.unscoped.where(tenant_identifier: TENANT).pluck(:id)

    Corvid::ReferralFollowUpRequest.unscoped.where(tenant_identifier: TENANT).delete_all
    Corvid::ReferralFollowUpRequest.unscoped.where(prc_referral_id: referral_ids).delete_all
    Corvid::ReferralStatusSync.unscoped.where(prc_referral_id: referral_ids).delete_all
    Corvid::Task.unscoped.where(tenant_identifier: TENANT).delete_all
    Corvid::Task.unscoped.where(taskable_type: "Corvid::PrcReferral", taskable_id: referral_ids).delete_all
    Corvid::Task.unscoped.where(taskable_type: "Corvid::Case", taskable_id: case_ids).delete_all
    Corvid::PrcReferral.unscoped.where(id: referral_ids).delete_all
    Corvid::Case.unscoped.where(id: case_ids).delete_all
    Corvid::CareTeamMember.unscoped.where(care_team_id: team_ids).delete_all
    Corvid::CareTeam.unscoped.where(id: team_ids).delete_all
  end

  # -- control ----------------------------------------------------------------

  test "with the query cache on and nothing changed the request is submitted" do
    referral = build_referral
    result, observed = submit_with_cache_and_concurrent_change

    assert observed[:query_cache_enabled], "fixture: the query cache must be on during submit"
    assert_equal :submitted, result.outcome, "expected submitted, got #{result.outcome.inspect}/#{result.reason.inspect}"
    assert_kind_of Corvid::ReferralFollowUpRequest, result.request
    assert result.request.persisted?
    assert_equal [ referral.id ],
                 Corvid::ReferralFollowUpRequest.unscoped.where(tenant_identifier: TENANT).pluck(:prc_referral_id)
  end

  # -- changes committed by another connection during the vault store ----------

  test "a membership ended through another connection during the store is determined no under the query cache" do
    team = build_team
    build_referral(team: team)
    result, observed = submit_with_cache_and_concurrent_change do
      Corvid::CareTeamMember.unscoped.where(care_team_id: team.id, practitioner_identifier: PROVIDER)
        .update_all(end_date: Date.current - 1)
    end

    assert_other_connection(observed)
    assert_equal Date.current - 1,
                 committed {
                   Corvid::CareTeamMember.unscoped.where(care_team_id: team.id, practitioner_identifier: PROVIDER)
                     .pick(:end_date)
                 },
                 "fixture: the membership end must be committed"
    assert_outcome result, :determined_no, :provider_not_on_referral
  end

  test "a care team deactivated through another connection during the store is determined no under the query cache" do
    team = build_team
    build_referral(team: team)
    result, observed = submit_with_cache_and_concurrent_change do
      Corvid::CareTeam.unscoped.where(id: team.id).update_all(status: "inactive")
    end

    assert_other_connection(observed)
    assert_equal "inactive", committed { Corvid::CareTeam.unscoped.where(id: team.id).pick(:status) },
                 "fixture: the deactivation must be committed"
    assert_outcome result, :determined_no, :care_team_inactive
  end

  test "a case repointed through another connection to a team without the provider is determined no under the query cache" do
    referral = build_referral
    other = build_team(members: [ OTHER_PROVIDER ])
    result, observed = submit_with_cache_and_concurrent_change do
      Corvid::Case.unscoped.where(id: referral.case_id).update_all(care_team_id: other.id)
    end

    assert_other_connection(observed)
    assert_equal other.id, committed { Corvid::Case.unscoped.where(id: referral.case_id).pick(:care_team_id) },
                 "fixture: the case repoint must be committed"
    assert_equal "active", committed { Corvid::CareTeam.unscoped.where(id: other.id).pick(:status) },
                 "fixture: other team active"
    assert_outcome result, :determined_no, :provider_not_on_referral
  end

  test "a referral repointed through another connection to another case cannot be determined under the query cache" do
    referral = build_referral
    other_case = build_case(build_team, patient: OTHER_PATIENT)
    result, observed = submit_with_cache_and_concurrent_change do
      Corvid::PrcReferral.unscoped.where(id: referral.id).update_all(case_id: other_case.id)
    end

    assert_other_connection(observed)
    assert_equal other_case.id, committed { Corvid::PrcReferral.unscoped.where(id: referral.id).pick(:case_id) },
                 "fixture: the referral repoint must be committed"
    assert_outcome result, :could_not_determine, :referral_changed
  end
end
