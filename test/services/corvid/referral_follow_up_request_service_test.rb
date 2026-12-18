# frozen_string_literal: true

require "test_helper"

# corvid#960: staff enter a follow-up request from a treating provider against
# an existing referral. The service looks the referral up by an explicit tenant
# (never the ambient one), requires the provider to be an active member of the
# referral case's active care team, checks every code and identifier, vaults
# the code lists (no corvid_* row holds a diagnosis, ADR 0003 §1) and fails
# closed. :determined_no means the request as given is refused (incomplete or
# malformed input, a provider not on the referral, an inactive team);
# :could_not_determine means something the service must look up is missing or
# unavailable (the referral, the care team, the vault). Nothing is written
# unless the request is submitted, and the referral never changes.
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
  VAULT_TOKEN = /\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/
  UNUSABLE_TOKENS = [ nil, "", "0f8e3c2a-5b7d-4e1f-9a6c-3d2b1e0f4a5c", "vault:abc" ].freeze

  teardown do
    Corvid.configuration.vault_text_gateway = nil
  end

  # Not valid UTF-8; built at runtime.
  def invalid_utf8(text = "pr")
    "#{text}\xFF".dup.force_encoding("UTF-8")
  end

  # -- fixtures ---------------------------------------------------------------

  def build_team(tenant: TENANT, members: [ PROVIDER ], status: "active", end_date: nil, start_date: nil)
    with_tenant(tenant) do
      team = Corvid::CareTeam.create!(name: "Team 960 #{SecureRandom.hex(3)}", facility_identifier: FACILITY,
                                      status: status)
      members.each do |id|
        team.add_member!(role: "treating_provider", practitioner_identifier: id, start_date: start_date,
                         end_date: end_date)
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
      submitted_at: T0 }.merge(overrides)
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

  # Records every vault lookup (single and batched) on the adapter that both
  # Corvid.adapter and Corvid.vault_text_gateway resolve through. Submit
  # must never look a token up.
  def count_vault_calls
    calls = []
    adapter = Corvid.adapter
    single = adapter.method(:dereference)
    many = adapter.method(:dereference_many)
    adapter.define_singleton_method(:dereference) do |token|
      calls << token
      single.call(token)
    end
    adapter.define_singleton_method(:dereference_many) do |tokens|
      calls.concat(Array(tokens))
      many.call(tokens)
    end
    calls
  end

  # Records every vault store as its keyword arguments, then stores. An
  # optional block runs before each store with the call number (a side effect
  # between the first checks and the insert) and may raise to simulate an
  # outage.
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

  def break_vault_store(error = IOError.new("synthetic vault outage"))
    Corvid.adapter.define_singleton_method(:store_text) { |**| raise error }
  end

  def fetch_text(token)
    Corvid.vault_text_gateway.fetch(token)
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
    assert_match VAULT_TOKEN, request.service_codes_token
    assert_match VAULT_TOKEN, request.diagnosis_codes_token
    assert_equal "99214", fetch_text(request.service_codes_token)
    assert_equal "C50.911", fetch_text(request.diagnosis_codes_token)
    assert_equal "urgent", request.urgency
    assert_equal T0, request.submitted_at
    assert_equal 1, stored_count
    with_tenant(TENANT) { assert_equal [ request.id ], referral.reload.follow_up_requests.pluck(:id) }
  end

  test "several codes are vaulted in order and round-trip through the vault" do
    build_referral
    request = assert_submitted(submit(service_codes: %w[99214 J9355], diagnosis_codes: %w[C50.911 R92.8]))
    request.reload
    assert_equal "C50.911,R92.8", fetch_text(request.diagnosis_codes_token)
    assert_equal "99214,J9355", fetch_text(request.service_codes_token)
    refute_equal request.diagnosis_codes_token, request.service_codes_token
  end

  test "no column of the stored row holds a submitted code" do
    build_referral
    request = assert_submitted(submit(service_codes: %w[99214 J9355], diagnosis_codes: %w[C50.911 R92.8]))
    values = Corvid::ReferralFollowUpRequest.unscoped.find(request.id).attributes.values.map(&:to_s)
    %w[C50.911 R92.8 99214 J9355].each do |code|
      assert values.none? { |v| v.include?(code) }, "#{code} must not appear in any stored column"
    end
  end

  test "each code list is stored through the vault under the referral's case, diagnosis then service" do
    referral = build_referral
    stores = count_store_calls
    assert_submitted(submit(service_codes: %w[99214 J9355], diagnosis_codes: %w[C50.911 R92.8]))
    assert_equal [
      { case_token: referral.case_id.to_s, kind: :diagnosis_codes, text: "C50.911,R92.8" },
      { case_token: referral.case_id.to_s, kind: :service_codes, text: "99214,J9355" }
    ], stores
  end

  test "submit never looks a token up in the vault" do
    build_referral
    calls = count_vault_calls
    assert_submitted(submit)
    assert_empty calls
  end

  test "record tokens are not accepted by submit in this slice" do
    build_referral
    stores = count_store_calls
    [ [], [ "dc_01J8ZB4Q6K7M2N3P4R5S6T7V8W" ] ].each do |tokens|
      assert_raises(ArgumentError) { service.submit(**valid_args, record_tokens: tokens) }
    end
    assert_equal 0, stored_count
    assert_empty stores
  end

  test "CPT and HCPCS shaped service codes are accepted" do
    build_referral
    %w[99214 0001F 0042T 0001U J9355 A0428 V5010].each do |code|
      assert_submitted(submit(service_codes: [ code ]))
    end
  end

  test "ICD-10-CM shaped diagnosis codes are accepted" do
    build_referral
    %w[C50.911 R92.8 C50 Z85.3].each do |code|
      assert_submitted(submit(diagnosis_codes: [ code ]))
    end
  end

  test "up to 25 service codes and 12 diagnosis codes are accepted" do
    build_referral
    services = Array.new(25) { |i| format("9%04d", i) }
    diagnoses = Array.new(12) { |i| format("R%02d.0", i) }
    request = assert_submitted(submit(service_codes: services, diagnosis_codes: diagnoses))
    assert_equal services.join(","), fetch_text(request.service_codes_token)
    assert_equal diagnoses.join(","), fetch_text(request.diagnosis_codes_token)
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

  test "an inactive care team is determined no as inactive" do
    build_referral(team: build_team(status: "inactive"))
    assert_outcome submit, :determined_no, :care_team_inactive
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

  test "a code entry that is not valid UTF-8 or holds a NUL is refused without raising" do
    build_referral
    [ [ invalid_utf8("C50.911") ], [ "C50.911\u0000" ], [ "C50.911", invalid_utf8("R92.8") ] ].each do |value|
      result = nil
      assert_nothing_raised { result = submit(diagnosis_codes: value) }
      assert_outcome result, :determined_no, :invalid_diagnosis_code
    end
    [ [ invalid_utf8("99214") ], [ "99214\u0000" ], [ "99214", invalid_utf8("J9355") ] ].each do |value|
      result = nil
      assert_nothing_raised { result = submit(service_codes: value) }
      assert_outcome result, :determined_no, :invalid_service_code
    end
  end

  test "input refusals never reach the vault" do
    build_referral
    stores = count_store_calls
    calls = count_vault_calls

    submit(diagnosis_codes: [ "C50.911", "breast cancer" ])
    submit(service_codes: [ "office visit" ])
    assert_empty stores, "a refused request must not store anything in the vault"
    assert_empty calls
  end

  # -- identifiers are bounded tokens, not free text ------------------------------

  NOT_IDENTIFIERS = [
    "Dr Synthetic Treating", "front desk", " pr_960_treating", "pr_960_treating ", "pr/960", "pr@960",
    "p" * 65, "pr_960\u0000", "pr_960\u00e9", 960, :pr_960_treating, [ "pr_960_treating" ], { id: "pr_960" }
  ].freeze

  test "a blank provider or entering staff identifier is missing, including whitespace only" do
    build_referral
    [ nil, "", "   ", "\t\n" ].each do |value|
      assert_outcome submit(provider_identifier: value), :determined_no, :missing_provider
      assert_outcome submit(entered_by_identifier: value), :determined_no, :missing_entered_by
    end
  end

  test "a free-text, oversized or non-String provider identifier is determined no as invalid" do
    build_referral
    (NOT_IDENTIFIERS + [ invalid_utf8 ]).each do |value|
      result = nil
      assert_nothing_raised { result = submit(provider_identifier: value) }
      assert_outcome result, :determined_no, :invalid_provider
    end
  end

  test "a free-text, oversized or non-String entering staff identifier is determined no as invalid" do
    build_referral
    (NOT_IDENTIFIERS + [ invalid_utf8("staff") ]).each do |value|
      result = nil
      assert_nothing_raised { result = submit(entered_by_identifier: value) }
      assert_outcome result, :determined_no, :invalid_entered_by
    end
  end

  test "identifiers with dot, hyphen and underscore up to 64 characters are accepted" do
    provider = "pr.960-treating_B"
    staff = "s#{'t' * 63}"
    build_referral(team: build_team(members: [ provider ]))
    request = assert_submitted(submit(provider_identifier: provider, entered_by_identifier: staff))
    assert_equal provider, request.reload.requesting_provider_identifier
    assert_equal staff, request.entered_by_identifier
  end

  test "a referral identifier that is not an identifier cannot be determined and raises nothing" do
    build_referral
    stores = count_store_calls
    [ "ref 960 a", "ref_960_a\u0000", invalid_utf8("ref_960_a"), "r" * 65, " ref_960_a", 960, :ref_960_a,
      [ REFERRAL_ID ] ].each do |value|
      result = nil
      assert_nothing_raised { result = submit(referral_identifier: value) }
      assert_outcome result, :could_not_determine, :referral_not_found
    end
    assert_empty stores
  end

  # -- amendment 2: a membership that has not started does not count -------------

  test "a provider whose membership starts tomorrow is determined no" do
    build_referral(team: build_team(start_date: Date.current + 1))
    assert_outcome submit, :determined_no, :provider_not_on_referral
  end

  test "a provider whose membership starts today is on the referral" do
    build_referral(team: build_team(start_date: Date.current))
    assert_submitted(submit)
  end

  test "a provider whose membership has no start date is on the referral" do
    build_referral(team: build_team(start_date: nil))
    assert_submitted(submit)
  end

  test "a future membership does not count even when it has not ended" do
    build_referral(team: build_team(start_date: Date.current + 30, end_date: Date.current + 365))
    assert_outcome submit, :determined_no, :provider_not_on_referral
  end

  # -- amendment 3: precedence ----------------------------------------------------

  INPUT_REFUSALS = {
    missing_provider: { provider_identifier: "" },
    missing_entered_by: { entered_by_identifier: "" },
    missing_diagnosis_codes: { diagnosis_codes: [] },
    missing_service_codes: { service_codes: [] },
    invalid_diagnosis_code: { diagnosis_codes: [ "c50.911" ] },
    invalid_service_code: { service_codes: [ "office visit" ] },
    invalid_provider: { provider_identifier: "Dr Synthetic Treating" },
    invalid_entered_by: { entered_by_identifier: "front desk" },
    invalid_urgency: { urgency: "emergency" },
    invalid_submitted_at: { submitted_at: "2026-03-02T15:00:00" }
  }.freeze

  test "an unknown referral with a malformed diagnosis code is determined no on the code" do
    build_referral
    assert_outcome submit(referral_identifier: "ref_960_missing", diagnosis_codes: [ "c50.911" ]),
                   :determined_no, :invalid_diagnosis_code
  end

  test "a referral only in another tenant with a malformed code gives the identical result as an unknown one" do
    build_referral(tenant: OTHER_TENANT, team: build_team(tenant: OTHER_TENANT))

    cross = submit(referral_identifier: REFERRAL_ID, diagnosis_codes: [ "c50.911" ])
    missing = submit(referral_identifier: "ref_960_missing", diagnosis_codes: [ "c50.911" ])

    assert_outcome cross, :determined_no, :invalid_diagnosis_code
    assert_equal [ missing.outcome, missing.reason, missing.request ], [ cross.outcome, cross.reason, cross.request ]
  end

  test "every input refusal precedes the referral lookup and the vault" do
    build_referral(tenant: OTHER_TENANT, team: build_team(tenant: OTHER_TENANT))
    calls = count_store_calls

    INPUT_REFUSALS.each do |reason, overrides|
      [ "ref_960_missing", REFERRAL_ID ].each do |identifier|
        assert_outcome submit(referral_identifier: identifier, **overrides), :determined_no, reason
      end
    end
    assert_empty calls
  end

  test "every input refusal precedes an ambiguous referral" do
    build_referral(facility: FACILITY)
    build_referral(facility: FACILITY_B, patient: "pt_960_b")

    INPUT_REFUSALS.each do |reason, overrides|
      assert_outcome submit(**overrides), :determined_no, reason
    end
  end

  test "every input refusal precedes the care-team check" do
    build_referral(team: nil)
    INPUT_REFUSALS.each do |reason, overrides|
      assert_outcome submit(**overrides), :determined_no, reason
    end
  end

  test "every input refusal precedes a provider-not-on-referral answer" do
    build_referral(team: build_team(members: [ OTHER_PROVIDER ]))
    INPUT_REFUSALS.except(:missing_provider, :invalid_provider).each do |reason, overrides|
      assert_outcome submit(**overrides), :determined_no, reason
    end
  end

  test "the referral lookup precedes the care-team check" do
    build_referral(facility: FACILITY, team: nil)
    build_referral(facility: FACILITY_B, patient: "pt_960_b", team: nil)
    assert_outcome submit, :could_not_determine, :referral_ambiguous
  end

  test "an unknown or ambiguous referral never reaches the vault" do
    build_referral(facility: FACILITY)
    build_referral(facility: FACILITY_B, patient: "pt_960_b")
    stores = count_store_calls
    assert_outcome submit(referral_identifier: "ref_960_missing"), :could_not_determine, :referral_not_found
    assert_outcome submit, :could_not_determine, :referral_ambiguous
    assert_empty stores
  end

  test "the care-team checks precede the vault store" do
    build_referral(identifier: "ref_960_notmember", patient: "pt_960_n", team: build_team(members: [ OTHER_PROVIDER ]))
    build_referral(identifier: "ref_960_noteam", patient: "pt_960_t", team: nil)
    build_referral(identifier: "ref_960_inactive", patient: "pt_960_i", team: build_team(status: "inactive"))
    build_referral(identifier: "ref_960_ended", patient: "pt_960_e", team: build_team(end_date: Date.current - 1))
    stores = count_store_calls

    assert_outcome submit(referral_identifier: "ref_960_notmember"), :determined_no, :provider_not_on_referral
    assert_outcome submit(referral_identifier: "ref_960_noteam"), :could_not_determine, :care_team_unknown
    assert_outcome submit(referral_identifier: "ref_960_inactive"), :determined_no, :care_team_inactive
    assert_outcome submit(referral_identifier: "ref_960_ended"), :determined_no, :provider_not_on_referral
    assert_empty stores, "the vault must not store anything for a request refused before the insert"
  end

  test "a provider not on the referral is answered even when the vault is down" do
    build_referral(team: build_team(members: [ OTHER_PROVIDER ]))
    break_vault_store

    result = nil
    assert_nothing_raised { result = submit }
    assert_outcome result, :determined_no, :provider_not_on_referral
  end

  # -- spec amendment 2: submitted_at is an input check ----------------------------

  INVALID_SUBMITTED_AT = [
    nil, "", "   ", "yesterday", "2026-03-02", "2026-03-02T15:00:00", "2026-03-02 15:00:00",
    "03/02/2026 15:00 UTC", 1_772_463_600, 0, Date.new(2026, 3, 2)
  ].freeze

  test "a submitted_at that is not a time is determined no, nothing is saved and no exception escapes" do
    build_referral
    INVALID_SUBMITTED_AT.each do |value|
      result = nil
      assert_nothing_raised { result = submit(submitted_at: value) }
      assert_outcome result, :determined_no, :invalid_submitted_at
    end
  end

  test "an invalid submitted_at precedes the referral lookup and the vault" do
    build_referral(tenant: OTHER_TENANT, team: build_team(tenant: OTHER_TENANT))
    calls = count_store_calls

    INVALID_SUBMITTED_AT.each do |value|
      [ "ref_960_missing", REFERRAL_ID ].each do |identifier|
        assert_outcome submit(referral_identifier: identifier, submitted_at: value), :determined_no,
                       :invalid_submitted_at
      end
    end
    assert_empty calls
  end

  test "an invalid submitted_at precedes an ambiguous referral, the care team and the provider check" do
    build_referral(facility: FACILITY, team: nil)
    build_referral(facility: FACILITY_B, patient: "pt_960_b", team: nil)
    assert_outcome submit(submitted_at: nil), :determined_no, :invalid_submitted_at

    build_referral(identifier: "ref_960_noteam", patient: "pt_960_c", team: nil)
    assert_outcome submit(referral_identifier: "ref_960_noteam", submitted_at: Date.new(2026, 3, 2)),
                   :determined_no, :invalid_submitted_at

    build_referral(identifier: "ref_960_notmember", patient: "pt_960_d", team: build_team(members: [ OTHER_PROVIDER ]))
    assert_outcome submit(referral_identifier: "ref_960_notmember", submitted_at: 1_772_463_600),
                   :determined_no, :invalid_submitted_at
  end

  test "an invalid submitted_at is determined no even when the vault is down" do
    build_referral
    break_vault_store

    result = nil
    assert_nothing_raised { result = submit(submitted_at: "2026-03-02") }
    assert_outcome result, :determined_no, :invalid_submitted_at
  end

  test "a Time or TimeWithZone submitted_at is accepted and stored as that instant" do
    build_referral
    [ T0, Time.new(2026, 3, 2, 10, 0, 0, "-05:00"), T0.in_time_zone("Pacific/Honolulu"),
      ActiveSupport::TimeZone["UTC"].local(2026, 3, 2, 15, 0, 0) ].each do |value|
      request = assert_submitted(submit(submitted_at: value))
      assert_equal T0, request.reload.submitted_at, "submitted_at #{value.inspect}"
    end
  end

  # -- amendment 3: submitted_at bounds ---------------------------------------------

  NOW = Time.utc(2026, 6, 1, 12, 0, 0)

  test "a submitted_at more than five minutes ahead, before 2000 or absurdly far out is determined no" do
    build_referral
    travel_to(NOW) do
      [ NOW + 5.minutes + 1.second, NOW + 1.day, NOW.in_time_zone("Pacific/Honolulu") + 6.minutes,
        Time.utc(1999, 12, 31, 23, 59, 59), Time.utc(1970, 1, 1), Time.utc(300_000, 1, 1),
        ActiveSupport::TimeZone["UTC"].local(300_000, 1, 1) ].each do |value|
        result = nil
        assert_nothing_raised { result = submit(submitted_at: value) }
        assert_outcome result, :determined_no, :invalid_submitted_at
      end
    end
  end

  test "a submitted_at at the bounds is accepted" do
    build_referral
    travel_to(NOW) do
      [ NOW + 5.minutes, NOW, Time.utc(2000, 1, 1, 0, 0, 0) ].each do |value|
        request = assert_submitted(submit(submitted_at: value))
        assert_equal value, request.reload.submitted_at
      end
    end
  end

  test "an out-of-bounds submitted_at is an input check before the referral lookup and the vault" do
    stores = count_store_calls
    travel_to(NOW) do
      assert_outcome submit(referral_identifier: "ref_960_missing", submitted_at: NOW + 1.hour),
                     :determined_no, :invalid_submitted_at
    end
    assert_empty stores
  end

  # -- vault store ----------------------------------------------------------------

  test "a vault store that raises cannot be determined and no exception escapes" do
    build_referral
    [ IOError.new("synthetic vault outage"), RuntimeError.new("synthetic"),
      Corvid::VaultTextGateway::StoreError.new("synthetic") ].each do |error|
      break_vault_store(error)
      result = nil
      assert_nothing_raised { result = submit }
      assert_outcome result, :could_not_determine, :vault_unavailable
    end
  end

  # Amendment 4: a token that does not match VAULT_TOKEN is its own reason,
  # distinct from an outage. The gateway itself turns an adapter's nil or ""
  # into StoreError, so the store is stubbed on a configured gateway here.
  test "a vault that returns no usable token cannot be determined as an unusable token" do
    build_referral
    UNUSABLE_TOKENS.each do |token|
      gateway = Corvid::VaultTextGateway.new
      gateway.define_singleton_method(:store) { |**| token }
      Corvid.configuration.vault_text_gateway = gateway

      result = nil
      assert_nothing_raised { result = submit }
      assert_outcome result, :could_not_determine, :vault_token_unusable
    end
  end

  test "an adapter token the gateway passes but that is not a vault token is unusable" do
    build_referral
    [ "0f8e3c2a-5b7d-4e1f-9a6c-3d2b1e0f4a5c", "vault:abc" ].each do |token|
      Corvid.adapter.define_singleton_method(:store_text) { |**| token }
      result = nil
      assert_nothing_raised { result = submit }
      assert_outcome result, :could_not_determine, :vault_token_unusable
    end
  end

  test "an unusable token on the second list cannot be determined and writes no row" do
    build_referral
    calls = 0
    gateway = Corvid::VaultTextGateway.new
    gateway.define_singleton_method(:store) do |**|
      calls += 1
      calls == 1 ? "dx_01HK8B7Z" : "vault:abc"
    end
    Corvid.configuration.vault_text_gateway = gateway

    assert_outcome submit, :could_not_determine, :vault_token_unusable
    assert_equal 2, calls
  end

  test "a configured gateway whose store raises NotImplementedError cannot be determined" do
    build_referral
    gateway = Corvid::VaultTextGateway.new
    gateway.define_singleton_method(:store) { |**| raise NotImplementedError, "synthetic unimplemented vault" }
    Corvid.configuration.vault_text_gateway = gateway

    result = nil
    assert_nothing_raised { result = submit }
    assert_outcome result, :could_not_determine, :vault_unavailable
  end

  test "a configured gateway whose store raises StoreError cannot be determined" do
    build_referral
    gateway = Corvid::VaultTextGateway.new
    gateway.define_singleton_method(:store) { |**| raise Corvid::VaultTextGateway::StoreError, "synthetic" }
    Corvid.configuration.vault_text_gateway = gateway

    result = nil
    assert_nothing_raised { result = submit }
    assert_outcome result, :could_not_determine, :vault_unavailable
  end

  test "a vault failure on the second list cannot be determined and writes no row" do
    build_referral
    stores = count_store_calls { |n| raise IOError, "synthetic vault outage" if n == 2 }
    result = nil
    assert_nothing_raised { result = submit }
    assert_outcome result, :could_not_determine, :vault_unavailable
    assert_equal 2, stores.size
  end

  # -- amendment 3: re-checked under the insert transaction ------------------------

  test "a membership ended between the first check and the insert is determined no" do
    build_referral
    count_store_calls do |n|
      next unless n == 1

      Corvid::CareTeamMember.unscoped.where(practitioner_identifier: PROVIDER)
        .update_all(end_date: Date.current - 1)
    end
    assert_outcome submit, :determined_no, :provider_not_on_referral
  end

  test "a case repointed to a team the provider is not on before the insert is determined no" do
    referral = build_referral
    other = build_team(members: [ OTHER_PROVIDER ])
    count_store_calls do |n|
      next unless n == 1

      Corvid::Case.unscoped.where(id: referral.case_id).update_all(care_team_id: other.id)
    end
    assert_outcome submit, :determined_no, :provider_not_on_referral
  end

  test "a referral deleted between the lookup and the insert cannot be determined and raises nothing" do
    referral = build_referral
    count_store_calls do |n|
      next unless n == 1

      Corvid::ReferralStatusSync.unscoped.where(prc_referral_id: referral.id).delete_all
      Corvid::Task.unscoped.where(taskable_type: "Corvid::PrcReferral", taskable_id: referral.id).delete_all
      Corvid::PrcReferral.unscoped.where(id: referral.id).delete_all
    end
    result = nil
    assert_nothing_raised { result = submit }
    refute Corvid::PrcReferral.unscoped.exists?(referral.id), "fixture: the referral must be gone"
    assert_outcome result, :could_not_determine, :referral_not_found
  end

  # -- amendment 4: the referral's case and the foreign key at insert --------------

  test "a referral repointed to another case between the lookup and the insert cannot be determined" do
    referral = build_referral
    other_team = build_team
    other_case = with_tenant(TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_960_b", facility_identifier: FACILITY, care_team_id: other_team.id)
    end
    count_store_calls do |n|
      next unless n == 1

      Corvid::PrcReferral.unscoped.where(id: referral.id).update_all(case_id: other_case.id)
    end
    result = nil
    assert_nothing_raised { result = submit }
    assert_equal other_case.id, Corvid::PrcReferral.unscoped.find(referral.id).case_id,
                 "fixture: the referral must now point at the other case"
    assert_outcome result, :could_not_determine, :referral_changed
  end

  test "a foreign key failure at insert cannot be determined as a missing referral and raises nothing" do
    build_referral
    klass = Corvid::ReferralFollowUpRequest
    klass.define_singleton_method(:create!) do |*, **|
      raise ActiveRecord::InvalidForeignKey, "synthetic foreign key failure"
    end
    begin
      result = nil
      assert_nothing_raised { result = submit }
      assert_outcome result, :could_not_determine, :referral_not_found
    ensure
      klass.singleton_class.send(:remove_method, :create!)
    end
    assert_submitted(submit)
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
