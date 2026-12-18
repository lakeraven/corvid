# frozen_string_literal: true

require "test_helper"

# corvid#960: a treating provider's follow-up request against an existing
# referral, entered by staff. The row is codes and vault tokens only (no
# free text), append-only, tenant-scoped, and every field fails closed:
# a malformed code, token, source or urgency is refused, never stored.
class Corvid::ReferralFollowUpRequestTest < ActiveSupport::TestCase
  TENANT = "tnt_960"
  OTHER_TENANT = "tnt_960_other"
  FACILITY = "fac_960"
  PROVIDER = "pr_960_treating"
  STAFF = "staff_960"
  TOKEN = "dc_01J8ZB4Q6K7M2N3P4R5S6T7V8W"
  T0 = Time.utc(2026, 3, 2, 15, 0, 0)

  def build_referral(suffix = "a")
    kase = Corvid::Case.create!(patient_identifier: "pt_960_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "ref_960_#{suffix}", facility_identifier: FACILITY)
  end

  def valid_attrs(referral, **overrides)
    { prc_referral: referral, facility_identifier: FACILITY, requesting_provider_identifier: PROVIDER,
      entered_by_identifier: STAFF, source: "staff_entry", urgency: "routine",
      service_codes: [ "99214" ], diagnosis_codes: [ "C50.911" ], record_tokens: [ TOKEN ],
      submitted_at: T0 }.merge(overrides)
  end

  def build_request(referral, **overrides)
    Corvid::ReferralFollowUpRequest.new(valid_attrs(referral, **overrides))
  end

  def create_request(referral, **overrides)
    Corvid::ReferralFollowUpRequest.create!(valid_attrs(referral, **overrides))
  end

  # Runs a statement expected to fail at the database inside a savepoint so the
  # surrounding test transaction stays usable.
  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(referral, overrides = {})
    { tenant_identifier: TENANT, facility_identifier: FACILITY, prc_referral_id: referral.id,
      requesting_provider_identifier: PROVIDER, entered_by_identifier: STAFF, source: "staff_entry",
      urgency: "routine", service_codes: [ "99214" ], diagnosis_codes: [ "C50.911" ],
      record_tokens: [ TOKEN ], submitted_at: T0 }.merge(overrides)
  end

  # Saves with the given overrides and asserts the save is refused with an
  # error on attr and nothing is written.
  def assert_refused_on(referral, attr, **overrides)
    request = build_request(referral, **overrides)
    refute request.save, "#{overrides.inspect} should be refused"
    assert request.errors[attr].any?, "expected an error on #{attr} for #{overrides.inspect}, got #{request.errors.to_hash}"
    assert_equal 0, Corvid::ReferralFollowUpRequest.unscoped.count
  end

  # -- constants and schema -------------------------------------------------

  test "source and urgency lists are exactly the pinned lists" do
    assert_equal %w[staff_entry], Corvid::ReferralFollowUpRequest::SOURCES
    assert_equal %w[routine urgent asap stat], Corvid::ReferralFollowUpRequest::URGENCIES
  end

  test "service code and record token patterns are the pinned patterns" do
    assert_equal(/\A(\d{4}[0-9FTU]|[A-V]\d{4})\z/, Corvid::ReferralFollowUpRequest::SERVICE_CODE)
    assert_equal(/\A[a-z]{2}_[A-Za-z0-9]{1,61}\z/, Corvid::ReferralFollowUpRequest::RECORD_TOKEN)
  end

  test "table is corvid_referral_follow_up_requests with the pinned columns" do
    assert_equal "corvid_referral_follow_up_requests", Corvid::ReferralFollowUpRequest.table_name
    expected = %w[id tenant_identifier facility_identifier prc_referral_id requesting_provider_identifier
                  entered_by_identifier source urgency service_codes diagnosis_codes record_tokens
                  submitted_at created_at updated_at]
    assert_equal expected.sort, Corvid::ReferralFollowUpRequest.column_names.sort
  end

  test "there is no free-text column, so no new PHI surface" do
    names = Corvid::ReferralFollowUpRequest.column_names
    %w[note reason comment description detail text].each do |word|
      assert names.none? { |n| n.include?(word) }, "column containing #{word.inspect} found in #{names.inspect}"
    end
    assert Corvid::ReferralFollowUpRequest.columns.none? { |c| c.type == :text }, "no text-typed column is allowed"
  end

  test "codes and tokens are NOT NULL string arrays defaulting to empty" do
    cols = Corvid::ReferralFollowUpRequest.columns_hash
    %w[service_codes diagnosis_codes record_tokens].each do |name|
      col = cols.fetch(name)
      assert col.array, "#{name} should be an array column"
      assert_equal :string, col.type, "#{name} should be a string array"
      assert_equal false, col.null, "#{name} should be NOT NULL"
      with_tenant(TENANT) do
        assert_equal [], Corvid::ReferralFollowUpRequest.new.public_send(name), "#{name} should default to []"
      end
    end
  end

  test "required columns are NOT NULL" do
    cols = Corvid::ReferralFollowUpRequest.columns_hash
    %w[tenant_identifier prc_referral_id requesting_provider_identifier entered_by_identifier source urgency
       submitted_at].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
  end

  # -- recording ------------------------------------------------------------

  test "records a follow-up request with codes, urgency, tokens and who entered it" do
    with_tenant(TENANT) do
      referral = build_referral
      request = create_request(referral, urgency: "urgent", service_codes: %w[99214 J9355],
                                         diagnosis_codes: %w[C50.911 R92.8])
      request.reload

      assert_equal TENANT, request.tenant_identifier
      assert_equal FACILITY, request.facility_identifier
      assert_equal referral.id, request.prc_referral_id
      assert_equal PROVIDER, request.requesting_provider_identifier
      assert_equal STAFF, request.entered_by_identifier
      assert_equal "staff_entry", request.source
      assert_equal "urgent", request.urgency
      assert_equal %w[99214 J9355], request.service_codes
      assert_equal %w[C50.911 R92.8], request.diagnosis_codes
      assert_equal [ TOKEN ], request.record_tokens
      assert_equal T0, request.submitted_at
      assert_equal [ request ], referral.follow_up_requests.to_a
    end
  end

  test "every urgency is accepted" do
    with_tenant(TENANT) do
      referral = build_referral
      Corvid::ReferralFollowUpRequest::URGENCIES.each do |u|
        assert create_request(referral, urgency: u).persisted?
      end
    end
  end

  test "an unknown source is refused, including a FHIR Task source not in this slice" do
    with_tenant(TENANT) do
      referral = build_referral
      [ "fhir_task", "portal", "", nil, "STAFF_ENTRY" ].each do |source|
        assert_refused_on(referral, :source, source: source)
      end
    end
  end

  test "an unknown or blank urgency is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      [ "emergency", "URGENT", "", nil, " urgent" ].each do |urgency|
        assert_refused_on(referral, :urgency, urgency: urgency)
      end
    end
  end

  test "a blank requesting provider is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      [ nil, "", "   " ].each do |value|
        assert_refused_on(referral, :requesting_provider_identifier, requesting_provider_identifier: value)
      end
    end
  end

  test "a blank entering staff identifier is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      [ nil, "", "   " ].each do |value|
        assert_refused_on(referral, :entered_by_identifier, entered_by_identifier: value)
      end
    end
  end

  test "submitted_at is required" do
    with_tenant(TENANT) { assert_refused_on(build_referral, :submitted_at, submitted_at: nil) }
  end

  test "a request needs a referral" do
    with_tenant(TENANT) do
      request = Corvid::ReferralFollowUpRequest.new(valid_attrs(nil))
      refute request.save
      assert request.errors[:prc_referral].any?
      assert_equal 0, Corvid::ReferralFollowUpRequest.unscoped.count
    end
  end

  # -- service codes --------------------------------------------------------

  test "CPT and HCPCS shaped service codes are accepted" do
    with_tenant(TENANT) do
      referral = build_referral
      %w[99214 0001F 0042T 0001U J9355 A0428 V5010].each do |code|
        assert create_request(referral, service_codes: [ code ]).persisted?, "#{code} should be accepted"
      end
    end
  end

  test "free text and malformed service codes are refused" do
    with_tenant(TENANT) do
      referral = build_referral
      [ "9921", "992145", "j9355", "W1234", "9921X", "office visit", " 99214", "99214 ", "", "99214\n" ].each do |code|
        assert_refused_on(referral, :service_codes, service_codes: [ code ])
      end
    end
  end

  test "one bad service code refuses the whole request" do
    with_tenant(TENANT) { assert_refused_on(build_referral, :service_codes, service_codes: [ "99214", "consult" ]) }
  end

  test "service codes must number 1 to 25" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_refused_on(referral, :service_codes, service_codes: [])
      assert_refused_on(referral, :service_codes, service_codes: nil)
      assert_refused_on(referral, :service_codes, service_codes: Array.new(26) { |i| format("9%04d", i) })
      assert create_request(referral, service_codes: Array.new(25) { |i| format("9%04d", i) }).persisted?
    end
  end

  # -- diagnosis codes ------------------------------------------------------

  test "ICD-10-CM shaped diagnosis codes are accepted" do
    with_tenant(TENANT) do
      referral = build_referral
      %w[C50.911 R92.8 C50 Z85.3].each do |code|
        assert create_request(referral, diagnosis_codes: [ code ]).persisted?, "#{code} should be accepted"
      end
    end
  end

  test "the diagnosis pattern is the scrubber's ICD-10-CM pattern" do
    pattern = Corvid::Rcm::ScrubChecks::ICD10_CM_CODE
    %w[C50.911 R92.8].each { |c| assert_match pattern, c }
    [ "c50.911", "C50.", "cancer", "123.4", "C50 911" ].each { |c| refute_match pattern, c }
  end

  test "malformed diagnosis codes are refused" do
    with_tenant(TENANT) do
      referral = build_referral
      [ "c50.911", "C50.", "cancer", "123.4", "C50 911", " C50.911", "C50.911 ", "" ].each do |code|
        assert_refused_on(referral, :diagnosis_codes, diagnosis_codes: [ code ])
      end
    end
  end

  test "one bad diagnosis code refuses the whole request" do
    with_tenant(TENANT) do
      assert_refused_on(build_referral, :diagnosis_codes, diagnosis_codes: [ "C50.911", "breast cancer" ])
    end
  end

  test "diagnosis codes must number 1 to 12" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_refused_on(referral, :diagnosis_codes, diagnosis_codes: [])
      assert_refused_on(referral, :diagnosis_codes, diagnosis_codes: nil)
      assert_refused_on(referral, :diagnosis_codes, diagnosis_codes: Array.new(13) { |i| format("R%02d.0", i) })
      assert create_request(referral, diagnosis_codes: Array.new(12) { |i| format("R%02d.0", i) }).persisted?
    end
  end

  # -- record tokens --------------------------------------------------------

  test "no record tokens is valid" do
    with_tenant(TENANT) do
      assert_equal [], create_request(build_referral, record_tokens: []).reload.record_tokens
    end
  end

  test "raw clinical text in place of a record token is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      long = "dc_#{'A' * 62}"
      [ "Pathology shows carcinoma", "DC_ABC123", "d_ABC123", "dc_", "dc-ABC123", "dc_ABC 123", " dc_ABC123",
        long ].each do |token|
        assert_refused_on(referral, :record_tokens, record_tokens: [ token ])
      end
    end
  end

  test "reference token prefixes are pinned to the Corvid reference token types" do
    assert_equal %w[pt pr rf], Corvid::ReferralFollowUpRequest::REFERENCE_TOKEN_PREFIXES
    assert_equal Corvid::FhirReference::CORVID_TOKEN_TYPES.keys.sort,
                 Corvid::ReferralFollowUpRequest::REFERENCE_TOKEN_PREFIXES.sort
  end

  test "a patient, practitioner or referral reference token is not a record and is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      %w[pt_960REFA pr_960REFB rf_960REFC].each do |token|
        assert_match Corvid::ReferralFollowUpRequest::RECORD_TOKEN, token, "fixture: #{token} is well-formed"
        assert_refused_on(referral, :record_tokens, record_tokens: [ token ])
        assert_refused_on(referral, :record_tokens, record_tokens: [ TOKEN, token ])
        refute build_request(referral, record_tokens: [ token ]).valid?
      end
    end
  end

  test "a token of the maximum length is accepted" do
    with_tenant(TENANT) do
      token = "dc_#{'A' * 61}"
      assert create_request(build_referral, record_tokens: [ token ]).persisted?
    end
  end

  test "record tokens must number at most 50 and may not be nil" do
    with_tenant(TENANT) do
      referral = build_referral
      tokens = Array.new(51) { |i| "dc_TOKEN#{i}" }
      assert_refused_on(referral, :record_tokens, record_tokens: tokens)
      assert_refused_on(referral, :record_tokens, record_tokens: nil)
      assert create_request(referral, record_tokens: tokens.first(50)).persisted?
    end
  end

  # -- database constraints (bypass model validation) -----------------------

  test "the database rejects an unknown source" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral, source: "fhir_task") ]) }
      assert_equal 0, Corvid::ReferralFollowUpRequest.count
    end
  end

  test "the database rejects an unknown urgency" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral, urgency: "whenever") ]) }
      assert_equal 0, Corvid::ReferralFollowUpRequest.count
    end
  end

  test "the database rejects a missing or blank requesting provider" do
    with_tenant(TENANT) do
      referral = build_referral
      [ nil, "", "   " ].each do |value|
        assert_db_rejects do
          Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral, requesting_provider_identifier: value) ])
        end
      end
      assert_equal 0, Corvid::ReferralFollowUpRequest.count
    end
  end

  test "the database rejects a missing or blank entering staff identifier" do
    with_tenant(TENANT) do
      referral = build_referral
      [ nil, "", "   " ].each do |value|
        assert_db_rejects do
          Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral, entered_by_identifier: value) ])
        end
      end
      assert_equal 0, Corvid::ReferralFollowUpRequest.count
    end
  end

  test "the database rejects a missing tenant identifier" do
    with_tenant(TENANT) do
      referral = build_referral
      # unscoped: insert_all would otherwise fill tenant_identifier from the default scope.
      assert_db_rejects do
        Corvid::ReferralFollowUpRequest.unscoped.insert_all([ raw_row(referral, tenant_identifier: nil) ])
      end
      assert_equal 0, Corvid::ReferralFollowUpRequest.unscoped.count
    end
  end

  test "the database accepts a valid raw row (the constraint tests are not vacuous)" do
    with_tenant(TENANT) do
      referral = build_referral
      Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral) ])
      assert_equal 1, Corvid::ReferralFollowUpRequest.count
    end
  end

  # -- append-only ------------------------------------------------------------

  # update/save returns false or raises; either way the row must be unchanged.
  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  test "a recorded request cannot be updated" do
    with_tenant(TENANT) do
      request = create_request(build_referral, urgency: "routine")

      assert refused? { request.update(urgency: "stat") }, "update should be refused"
      assert refused? { request.update!(diagnosis_codes: [ "R92.8" ]) }, "update! should be refused"
      request.requesting_provider_identifier = "pr_960_other"
      assert refused? { request.save }, "save should be refused"

      fresh = Corvid::ReferralFollowUpRequest.find(request.id)
      assert_equal "routine", fresh.urgency
      assert_equal [ "C50.911" ], fresh.diagnosis_codes
      assert_equal PROVIDER, fresh.requesting_provider_identifier
    end
  end

  test "a recorded request cannot be destroyed" do
    with_tenant(TENANT) do
      request = create_request(build_referral)

      assert refused? { request.destroy }, "destroy should be refused"
      assert refused? { request.destroy! }, "destroy! should be refused"
      assert Corvid::ReferralFollowUpRequest.exists?(request.id)
    end
  end

  test "a referral with follow-up requests cannot be destroyed out from under them" do
    with_tenant(TENANT) do
      referral = build_referral
      request = create_request(referral)

      assert refused? { referral.destroy }, "referral destroy should be refused while follow-up requests exist"
      assert Corvid::ReferralFollowUpRequest.exists?(request.id)
      assert Corvid::PrcReferral.exists?(referral.id)
    end
  end

  # -- tenant isolation -------------------------------------------------------

  test "another tenant's requests are invisible" do
    with_tenant(OTHER_TENANT) { create_request(build_referral("iso")) }

    with_tenant(TENANT) do
      assert_equal 0, Corvid::ReferralFollowUpRequest.count
      assert_empty Corvid::ReferralFollowUpRequest.all.to_a
    end
    with_tenant(OTHER_TENANT) { assert_equal 1, Corvid::ReferralFollowUpRequest.count }
  end

  test "requests take the current tenant when none is given" do
    with_tenant(TENANT) do
      assert_equal TENANT, create_request(build_referral).tenant_identifier
    end
  end

  test "a request whose tenant differs from its referral's tenant is invalid" do
    referral = nil
    with_tenant(OTHER_TENANT) { referral = build_referral("xt") }

    with_tenant(TENANT) do
      request = build_request(referral)
      refute request.valid?
      assert_match(/same tenant/, request.errors[:prc_referral].first)
    end
    assert_equal 0, Corvid::ReferralFollowUpRequest.unscoped.count
  end
end
