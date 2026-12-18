# frozen_string_literal: true

require "test_helper"

# corvid#960: staff enter a follow-up request from a treating provider against
# an existing referral. The service looks the referral up by an explicit tenant
# (never the ambient one), requires the provider to be an active member of the
# referral case's active care team, checks every code and vault token, and
# fails closed. Outcomes distinguish "could not determine" (missing or
# unresolvable data) from "determined no" (data present and refused). Nothing
# is written unless the request is submitted, and the referral never changes.
class Corvid::ReferralFollowUpRequestServiceTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  TENANT = "tnt_960"
  OTHER_TENANT = "tnt_960_other"
  FACILITY = "fac_960"
  FACILITY_B = "fac_960_b"
  REFERRAL_ID = "ref_960_a"
  PROVIDER = "pr_960_treating"
  OTHER_PROVIDER = "pr_960_other"
  STAFF = "staff_960"
  T0 = Time.utc(2026, 3, 2, 15, 0, 0)

  setup do
    @token = Corvid.adapter.store_text(case_token: "cs_960", kind: :documents, text: "synthetic consult note 960")
  end

  # -- fixtures ---------------------------------------------------------------

  def build_team(tenant: TENANT, members: [ PROVIDER ], status: "active", end_date: nil)
    with_tenant(tenant) do
      team = Corvid::CareTeam.create!(name: "Team 960 #{SecureRandom.hex(3)}", facility_identifier: FACILITY,
                                      status: status)
      members.each do |id|
        team.add_member!(role: "treating_provider", practitioner_identifier: id, end_date: end_date)
      end
      team
    end
  end

  def build_referral(tenant: TENANT, facility: FACILITY, identifier: REFERRAL_ID, team: :default,
                     status: "draft", patient: "pt_960_a")
    team = build_team(tenant: tenant) if team == :default
    with_tenant(tenant) do
      # care_team_id, not care_team: a team from another tenant is linked by id
      # as a stale or forged link would be, without loading it through scope.
      kase = Corvid::Case.create!(patient_identifier: patient, facility_identifier: facility, care_team_id: team&.id)
      Corvid::PrcReferral.create!(case: kase, referral_identifier: identifier, facility_identifier: facility,
                                  status: status)
    end
  end

  def service(tenant: TENANT, facility: nil)
    Corvid::ReferralFollowUpRequestService.new(tenant: tenant, facility: facility)
  end

  def valid_args(**overrides)
    { referral_identifier: REFERRAL_ID, provider_identifier: PROVIDER, entered_by_identifier: STAFF,
      service_codes: [ "99214" ], diagnosis_codes: [ "C50.911" ], urgency: "urgent",
      record_tokens: [ @token ], submitted_at: T0 }.merge(overrides)
  end

  def submit(svc = service, **overrides)
    svc.submit(**valid_args(**overrides))
  end

  def stored_count
    Corvid::ReferralFollowUpRequest.unscoped.count
  end

  def assert_outcome(result, outcome, reason)
    assert_kind_of Corvid::ReferralFollowUpRequestService::Result, result
    assert_equal outcome, result.outcome, "outcome (reason was #{result.reason.inspect})"
    assert_equal reason, result.reason
    assert_nil result.request, "no request is returned unless submitted"
    assert_equal 0, stored_count, "no row is written for #{outcome}/#{reason}"
  end

  def assert_submitted(result)
    assert_kind_of Corvid::ReferralFollowUpRequestService::Result, result
    assert_equal :submitted, result.outcome, "expected submitted, got #{result.outcome.inspect}/#{result.reason.inspect}"
    assert_kind_of Corvid::ReferralFollowUpRequest, result.request
    assert result.request.persisted?
    result.request
  end

  # -- construction -----------------------------------------------------------

  test "a blank tenant is refused at construction" do
    [ nil, "", "   " ].each do |tenant|
      assert_raises(Corvid::MissingTenantContextError) { service(tenant: tenant) }
    end
  end

  test "a blank tenant is never filled from the ambient tenant" do
    with_tenant(TENANT) do
      assert_raises(Corvid::MissingTenantContextError) { service(tenant: nil) }
    end
  end

  test "the service uses the explicit tenant scope" do
    assert_includes Corvid::ReferralFollowUpRequestService.ancestors, Corvid::ExplicitTenantScope
  end

  # -- submitted ----------------------------------------------------------------

  test "a treating provider on the referral's care team gets a saved request" do
    referral = build_referral
    request = assert_submitted(submit)
    request.reload

    assert_equal TENANT, request.tenant_identifier
    assert_equal FACILITY, request.facility_identifier
    assert_equal referral.id, request.prc_referral_id
    assert_equal "staff_entry", request.source
    assert_equal PROVIDER, request.requesting_provider_identifier
    assert_equal STAFF, request.entered_by_identifier
    assert_equal [ "99214" ], request.service_codes
    assert_equal [ "C50.911" ], request.diagnosis_codes
    assert_equal "urgent", request.urgency
    assert_equal [ @token ], request.record_tokens
    assert_equal T0, request.submitted_at
    assert_equal 1, stored_count
    with_tenant(TENANT) { assert_equal [ request.id ], referral.reload.follow_up_requests.pluck(:id) }
  end

  test "several codes and tokens are kept in order" do
    build_referral
    second = Corvid.adapter.store_text(case_token: "cs_960", kind: :documents, text: "synthetic pathology 960")
    request = assert_submitted(
      submit(service_codes: %w[99214 J9355], diagnosis_codes: %w[C50.911 R92.8], record_tokens: [ @token, second ])
    )
    assert_equal %w[99214 J9355], request.reload.service_codes
    assert_equal %w[C50.911 R92.8], request.diagnosis_codes
    assert_equal [ @token, second ], request.record_tokens
  end

  test "record tokens default to none" do
    build_referral
    args = valid_args
    args.delete(:record_tokens)
    request = assert_submitted(service.submit(**args))
    assert_equal [], request.reload.record_tokens
  end

  test "submitted_at defaults to the current time" do
    build_referral
    travel_to(Time.utc(2026, 4, 1, 9, 30, 0)) do
      args = valid_args
      args.delete(:submitted_at)
      request = assert_submitted(service.submit(**args))
      assert_equal Time.utc(2026, 4, 1, 9, 30, 0), request.reload.submitted_at
    end
  end

  test "submission works with no ambient tenant and with the same ambient tenant" do
    build_referral
    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_submitted(submit)
    with_tenant(TENANT) { assert_submitted(submit) }
    assert_equal 2, stored_count
  end

  test "a member whose end date is today is still active" do
    build_referral(team: build_team(end_date: Date.current))
    assert_submitted(submit)
  end

  # -- referral lookup ----------------------------------------------------------

  test "an unknown referral cannot be determined and nothing is saved" do
    build_referral
    assert_outcome submit(referral_identifier: "ref_960_missing"), :could_not_determine, :referral_not_found
  end

  test "a blank referral identifier cannot be determined" do
    build_referral
    [ nil, "", "   " ].each do |identifier|
      assert_outcome submit(referral_identifier: identifier), :could_not_determine, :referral_not_found
    end
  end

  test "a referral that exists only in another tenant looks exactly like a missing one" do
    build_referral(tenant: OTHER_TENANT, team: build_team(tenant: OTHER_TENANT))

    cross = submit(referral_identifier: REFERRAL_ID)
    missing = submit(referral_identifier: "ref_960_missing")

    assert_outcome cross, :could_not_determine, :referral_not_found
    assert_equal [ missing.outcome, missing.reason, missing.request ], [ cross.outcome, cross.reason, cross.request ]
  end

  test "the same identifier in two facilities is ambiguous without a facility" do
    build_referral(facility: FACILITY)
    build_referral(facility: FACILITY_B, patient: "pt_960_b")
    assert_outcome submit, :could_not_determine, :referral_ambiguous
  end

  test "a service with a facility resolves the referral in that facility only" do
    build_referral(facility: FACILITY)
    in_b = build_referral(facility: FACILITY_B, patient: "pt_960_b")

    request = assert_submitted(submit(service(facility: FACILITY_B)))
    assert_equal in_b.id, request.prc_referral_id
    assert_equal FACILITY_B, request.facility_identifier
  end

  test "a referral in another facility is not found by a facility-bound service" do
    build_referral(facility: FACILITY)
    assert_outcome submit(service(facility: FACILITY_B)), :could_not_determine, :referral_not_found
  end

  test "a conflicting ambient tenant raises and writes nothing" do
    build_referral
    with_tenant(OTHER_TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) { submit }
    end
    assert_equal 0, stored_count
  end

  # -- provider on the referral -------------------------------------------------

  test "a case with no care team cannot be determined" do
    build_referral(team: nil)
    assert_outcome submit, :could_not_determine, :care_team_unknown
  end

  test "a care team in another tenant cannot be determined, even if the provider is on it" do
    foreign = build_team(tenant: OTHER_TENANT, members: [ PROVIDER ])
    build_referral(team: foreign)
    assert_outcome submit, :could_not_determine, :care_team_unknown
  end

  test "a provider not on the care team is determined no" do
    build_referral(team: build_team(members: [ OTHER_PROVIDER ]))
    assert_outcome submit, :determined_no, :provider_not_on_referral
  end

  test "a provider on a different referral's care team is determined no" do
    build_referral(team: build_team(members: [ OTHER_PROVIDER ]))
    build_referral(identifier: "ref_960_other", patient: "pt_960_other", team: build_team(members: [ PROVIDER ]))
    assert_outcome submit, :determined_no, :provider_not_on_referral
  end

  test "a provider whose membership has ended is determined no" do
    build_referral(team: build_team(end_date: Date.current - 1))
    assert_outcome submit, :determined_no, :provider_not_on_referral
  end

  test "a provider on an inactive care team is determined no" do
    build_referral(team: build_team(status: "inactive"))
    assert_outcome submit, :determined_no, :provider_not_on_referral
  end

  # -- input refusals -------------------------------------------------------------

  test "a missing provider is refused" do
    build_referral
    [ nil, "", "   " ].each do |value|
      assert_outcome submit(provider_identifier: value), :determined_no, :missing_provider
    end
  end

  test "a missing entering staff member is refused" do
    build_referral
    [ nil, "", "   " ].each do |value|
      assert_outcome submit(entered_by_identifier: value), :determined_no, :missing_entered_by
    end
  end

  test "absent diagnosis codes are refused" do
    build_referral
    [ nil, [] ].each do |value|
      assert_outcome submit(diagnosis_codes: value), :determined_no, :missing_diagnosis_codes
    end
  end

  test "absent service codes are refused" do
    build_referral
    [ nil, [] ].each do |value|
      assert_outcome submit(service_codes: value), :determined_no, :missing_service_codes
    end
  end

  test "malformed diagnosis codes are refused, not coerced" do
    build_referral
    [ [ "c50.911" ], [ "C50." ], [ "cancer" ], [ "123.4" ], [ "C50 911" ], [ " C50.911" ], [ "C50.911 " ],
      [ "C50.911", "breast cancer" ], "C50.911", [ 50 ], [ nil ], [ [ "C50.911" ] ], [ :"C50.911" ],
      Array.new(13) { |i| format("R%02d.0", i) } ].each do |value|
      assert_outcome submit(diagnosis_codes: value), :determined_no, :invalid_diagnosis_code
    end
  end

  test "malformed service codes are refused, not coerced" do
    build_referral
    [ [ "office visit" ], [ "9921" ], [ "j9355" ], [ "99214 " ], [ " 99214" ], [ "99214", "consult" ], "99214",
      [ 99_214 ], [ nil ], [ [ "99214" ] ], [ :"99214" ],
      Array.new(26) { |i| format("9%04d", i) } ].each do |value|
      assert_outcome submit(service_codes: value), :determined_no, :invalid_service_code
    end
  end

  test "an unknown urgency is refused" do
    build_referral
    [ nil, "", "emergency", "URGENT", " urgent", :urgent, 1 ].each do |value|
      assert_outcome submit(urgency: value), :determined_no, :invalid_urgency
    end
  end

  test "raw clinical text or a malformed token in place of a record token is refused" do
    build_referral
    [ [ "Pathology shows carcinoma" ], [ " #{@token}" ], [ "DC_ABC123" ], [ @token, "see attached" ],
      "Pathology shows carcinoma", nil, [ nil ], [ 12_345 ], [ [ @token ] ],
      Array.new(51) { @token } ].each do |value|
      assert_outcome submit(record_tokens: value), :determined_no, :invalid_record_token
    end
  end

  test "input refusals never reach the vault" do
    build_referral
    calls = 0
    adapter = Corvid.adapter
    original = adapter.method(:dereference)
    adapter.define_singleton_method(:dereference) do |token|
      calls += 1
      original.call(token)
    end

    submit(record_tokens: [ "Pathology shows carcinoma" ])
    assert_equal 0, calls, "a malformed token must not be sent to the vault"
  end

  # -- vault resolution -----------------------------------------------------------

  test "a well-formed token the vault does not resolve cannot be determined" do
    build_referral
    assert_outcome submit(record_tokens: [ "dc_01J8ZB4Q6K7M2N3P4R5S6T7V8W" ]), :could_not_determine,
                   :record_token_unresolved
  end

  test "one unresolved token among resolved ones cannot be determined" do
    build_referral
    assert_outcome submit(record_tokens: [ @token, "dc_UNRESOLVED960" ]), :could_not_determine,
                   :record_token_unresolved
  end

  test "a vault that raises cannot be determined and no exception escapes" do
    build_referral
    Corvid.adapter.define_singleton_method(:dereference) { |_token| raise IOError, "synthetic vault outage" }

    result = nil
    assert_nothing_raised { result = submit }
    assert_outcome result, :could_not_determine, :vault_unavailable
  end

  # -- referral untouched ---------------------------------------------------------

  %w[authorized submitted].each do |status|
    test "submitting against a #{status} referral changes nothing on the referral" do
      referral = build_referral(status: status)
      before = with_tenant(TENANT) { Corvid::PrcReferral.find(referral.id).attributes }
      syncs_before = Corvid::ReferralStatusSync.unscoped.count

      travel_to(Time.current + 1.hour) do
        assert_no_enqueued_jobs(only: Corvid::ReferralStatusSyncJob) do
          assert_submitted(submit)
        end
      end

      after = with_tenant(TENANT) { Corvid::PrcReferral.find(referral.id).attributes }
      assert_equal status, after["status"]
      assert_equal before["updated_at"], after["updated_at"]
      assert_equal before, after
      assert_equal syncs_before, Corvid::ReferralStatusSync.unscoped.count
    end
  end

  test "a refused submission changes nothing on the referral either" do
    referral = build_referral(status: "authorized", team: build_team(members: [ OTHER_PROVIDER ]))
    before = with_tenant(TENANT) { Corvid::PrcReferral.find(referral.id).attributes }

    assert_outcome submit, :determined_no, :provider_not_on_referral

    assert_equal before, with_tenant(TENANT) { Corvid::PrcReferral.find(referral.id).attributes }
  end
end
