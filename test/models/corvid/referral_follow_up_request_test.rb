# frozen_string_literal: true

require "test_helper"

# corvid#960: a treating provider's follow-up request against an existing
# referral, entered by staff. The row holds no code and no free text: the
# diagnosis and service code lists are vaulted and only their tokens are kept
# (ADR 0003 §1, like corvid_claim_submissions.diagnosis_codes_token). It is
# append-only and tenant-scoped, and every field fails closed: a malformed
# token, identifier, source or urgency is refused, never stored.
class Corvid::ReferralFollowUpRequestTest < ActiveSupport::TestCase
  TENANT = "tnt_960"
  OTHER_TENANT = "tnt_960_other"
  FACILITY = "fac_960"
  PROVIDER = "pr_960_treating"
  STAFF = "staff_960"
  DIAGNOSIS_TOKEN = "tx_01J8ZB4Q6K7M2N3P4R5S6T7V8W"
  SERVICE_TOKEN = "tx_01J8ZB4Q6K7M2N3P4R5S6T7V8X"
  # Not valid UTF-8; built at runtime so the source stays clean.
  INVALID_UTF8 = "pr\xFF".dup.force_encoding("UTF-8")
  T0 = Time.utc(2026, 3, 2, 15, 0, 0)

  def build_referral(suffix = "a")
    kase = Corvid::Case.create!(patient_identifier: "pt_960_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "ref_960_#{suffix}", facility_identifier: FACILITY)
  end

  def valid_attrs(referral, **overrides)
    { prc_referral: referral, facility_identifier: FACILITY, requesting_provider_identifier: PROVIDER,
      entered_by_identifier: STAFF, source: "staff_entry", urgency: "routine",
      service_codes_token: SERVICE_TOKEN, diagnosis_codes_token: DIAGNOSIS_TOKEN,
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
      urgency: "routine", service_codes_token: SERVICE_TOKEN, diagnosis_codes_token: DIAGNOSIS_TOKEN,
      submitted_at: T0 }.merge(overrides)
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

  test "service code and identifier patterns are the pinned patterns" do
    assert_equal(/\A(\d{4}[0-9FTU]|[A-V]\d{4})\z/, Corvid::ReferralFollowUpRequest::SERVICE_CODE)
    assert_equal(/\A[A-Za-z0-9._-]{1,64}\z/, Corvid::ReferralFollowUpRequest::IDENTIFIER)
  end

  # Amendment 4: ADR 0003 §4 token shape (lowercase type prefix, underscore,
  # opaque body; prefixes such as tnt_ are three letters).
  test "the vault token pattern is the pinned ADR 0003 §4 pattern" do
    assert_equal(/\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/, Corvid::ReferralFollowUpRequest::VAULT_TOKEN)
  end

  test "record tokens are not part of this slice" do
    refute Corvid::ReferralFollowUpRequest.const_defined?(:RECORD_TOKEN, false)
    refute Corvid::ReferralFollowUpRequest.const_defined?(:REFERENCE_TOKEN_PREFIXES, false)
  end

  test "table is corvid_referral_follow_up_requests with the pinned columns" do
    assert_equal "corvid_referral_follow_up_requests", Corvid::ReferralFollowUpRequest.table_name
    expected = %w[id tenant_identifier facility_identifier prc_referral_id requesting_provider_identifier
                  entered_by_identifier source urgency service_codes_token diagnosis_codes_token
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

  test "no column holds a diagnosis or service code (ADR 0003 §1)" do
    names = Corvid::ReferralFollowUpRequest.column_names
    %w[service_codes diagnosis_codes record_tokens].each do |name|
      refute_includes names, name
    end
    assert Corvid::ReferralFollowUpRequest.columns.none? { |c| c.respond_to?(:array) && c.array },
           "no array column is allowed"
  end

  test "the code tokens are NOT NULL string columns with no default" do
    cols = Corvid::ReferralFollowUpRequest.columns_hash
    %w[service_codes_token diagnosis_codes_token].each do |name|
      col = cols.fetch(name)
      assert_equal :string, col.type, "#{name} should be a string"
      refute col.array, "#{name} should not be an array"
      assert_equal false, col.null, "#{name} should be NOT NULL"
      assert_nil col.default, "#{name} should have no default"
    end
  end

  test "required columns are NOT NULL" do
    cols = Corvid::ReferralFollowUpRequest.columns_hash
    %w[tenant_identifier prc_referral_id requesting_provider_identifier entered_by_identifier source urgency
       service_codes_token diagnosis_codes_token submitted_at].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
  end

  # -- recording ------------------------------------------------------------

  test "records a follow-up request with code tokens, urgency and who entered it" do
    with_tenant(TENANT) do
      referral = build_referral
      request = create_request(referral, urgency: "urgent")
      request.reload

      assert_equal TENANT, request.tenant_identifier
      assert_equal FACILITY, request.facility_identifier
      assert_equal referral.id, request.prc_referral_id
      assert_equal PROVIDER, request.requesting_provider_identifier
      assert_equal STAFF, request.entered_by_identifier
      assert_equal "staff_entry", request.source
      assert_equal "urgent", request.urgency
      assert_equal SERVICE_TOKEN, request.service_codes_token
      assert_equal DIAGNOSIS_TOKEN, request.diagnosis_codes_token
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

  # -- identifiers are bounded tokens, not free text ---------------------------

  NOT_IDENTIFIERS = [
    "Dr Synthetic Treating", "front desk", " pr_960", "pr_960 ", "pr_960\n", "pr/960", "pr:960", "pr@960",
    "p" * 65, "pr\u0000960", "pr_960\u00e9"
  ].freeze

  test "identifiers made of letters, digits, dot, underscore and hyphen up to 64 characters are accepted" do
    with_tenant(TENANT) do
      referral = build_referral
      [ "a", "pr.960-treating_B", "p" * 64, "123" ].each do |value|
        assert create_request(referral, requesting_provider_identifier: value).persisted?, "provider #{value.inspect}"
        assert create_request(referral, entered_by_identifier: value).persisted?, "entered_by #{value.inspect}"
      end
    end
  end

  test "a free-text or oversized requesting provider is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      NOT_IDENTIFIERS.each do |value|
        assert_refused_on(referral, :requesting_provider_identifier, requesting_provider_identifier: value)
      end
    end
  end

  test "a free-text or oversized entering staff identifier is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      NOT_IDENTIFIERS.each do |value|
        assert_refused_on(referral, :entered_by_identifier, entered_by_identifier: value)
      end
    end
  end

  test "an identifier that is not valid UTF-8 is refused without raising" do
    with_tenant(TENANT) do
      referral = build_referral
      refute INVALID_UTF8.valid_encoding?, "fixture: must be invalid UTF-8"
      assert_nothing_raised do
        assert_refused_on(referral, :requesting_provider_identifier, requesting_provider_identifier: INVALID_UTF8.dup)
        assert_refused_on(referral, :entered_by_identifier, entered_by_identifier: INVALID_UTF8.dup)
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

  # -- code tokens ------------------------------------------------------------

  test "the diagnosis pattern is the scrubber's ICD-10-CM pattern" do
    pattern = Corvid::Rcm::ScrubChecks::ICD10_CM_CODE
    %w[C50.911 R92.8].each { |c| assert_match pattern, c }
    [ "c50.911", "C50.", "cancer", "123.4", "C50 911" ].each { |c| refute_match pattern, c }
  end

  test "well-formed vault tokens are accepted for both code lists" do
    with_tenant(TENANT) do
      referral = build_referral
      [ "tx_A", "dx_01J8ZB4Q6K7M2N3P4R5S6T7V8W", "tx_#{'A' * 61}", "tx_#{'A' * 62}", "dxc_01HK8B",
        "dx_01HK-8B7Z", "tx_#{'A' * 128}" ].each do |token|
        assert create_request(referral, diagnosis_codes_token: token).persisted?, "diagnosis token #{token}"
        assert create_request(referral, service_codes_token: token).persisted?, "service token #{token}"
      end
    end
  end

  NOT_TOKENS = [
    nil, "", "   ", "C50.911", "C50.911,R92.8", "99214", "99214,J9355", "TX_ABC123", "t_ABC123", "tx_",
    "tx-ABC123", "tx_ABC 123", " tx_ABC123", "tx_ABC123 ", "tx_ABC123\n", "tx_ABC\u0000123",
    "tx_#{'A' * 129}", "abcde_X", "tx_ABC.123", "vault:abc", "0f8e3c2a-5b7d-4e1f-9a6c-3d2b1e0f4a5c"
  ].freeze

  test "a missing, blank or malformed diagnosis codes token is refused, so a raw code cannot be stored" do
    with_tenant(TENANT) do
      referral = build_referral
      NOT_TOKENS.each do |value|
        assert_refused_on(referral, :diagnosis_codes_token, diagnosis_codes_token: value)
      end
    end
  end

  test "a missing, blank or malformed service codes token is refused, so a raw code cannot be stored" do
    with_tenant(TENANT) do
      referral = build_referral
      NOT_TOKENS.each do |value|
        assert_refused_on(referral, :service_codes_token, service_codes_token: value)
      end
    end
  end

  test "a token that is not valid UTF-8 is refused without raising" do
    with_tenant(TENANT) do
      referral = build_referral
      bad = "tx_A\xFF".dup.force_encoding("UTF-8")
      assert_nothing_raised do
        assert_refused_on(referral, :diagnosis_codes_token, diagnosis_codes_token: bad)
        assert_refused_on(referral, :service_codes_token, service_codes_token: bad.dup)
      end
    end
  end

  # -- submitted_at is checked as given, never cast ------------------------------

  def build_referral_without_facility(suffix = "nf")
    kase = Corvid::Case.create!(patient_identifier: "pt_960_#{suffix}")
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "ref_960_#{suffix}")
  end

  test "submitted_at bounds are pinned constants" do
    assert_equal Time.utc(2000, 1, 1), Corvid::ReferralFollowUpRequest::SUBMITTED_AT_FLOOR
    assert_equal 5.minutes, Corvid::ReferralFollowUpRequest::FUTURE_TOLERANCE
  end

  test "a submitted_at that is not a Time, TimeWithZone or DateTime is refused, never cast" do
    with_tenant(TENANT) do
      referral = build_referral
      [ "next tuesday", "2026-03-02", "2026-03-02T15:00:00Z", Date.new(2026, 3, 2),
        1_772_463_600, 1_772_463_600.5, true ].each do |value|
        assert_refused_on(referral, :submitted_at, submitted_at: value)
      end
    end
  end

  test "a submitted_at before the floor or beyond the future tolerance is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0) do
        [ Time.utc(1999, 12, 31, 23, 59, 59), T0 + 10.minutes, Time.utc(2999, 1, 1) ].each do |value|
          assert_refused_on(referral, :submitted_at, submitted_at: value)
        end
      end
    end
  end

  test "a submitted_at at the floor, now, within tolerance, or a TimeWithZone is accepted" do
    with_tenant(TENANT) do
      referral = build_referral
      travel_to(T0 + 1.day) do
        [ Time.utc(2000, 1, 1), T0, T0.in_time_zone("America/Denver"), Time.current + 4.minutes,
          DateTime.new(2026, 3, 2, 15, 0, 0) ].each do |value|
          assert create_request(referral, submitted_at: value).persisted?, "submitted_at #{value.inspect}"
        end
      end
    end
  end

  # -- non-String values for String attributes are refused, never cast -------------

  NON_STRING_ATTRIBUTES = {
    requesting_provider_identifier: [ 12_345, :pr_960_treating ],
    entered_by_identifier: [ 12_345, :staff_960 ],
    service_codes_token: [ 12_345, :tx_ABC ],
    diagnosis_codes_token: [ 12_345, :tx_ABC ],
    source: [ 12_345, :staff_entry ],
    urgency: [ 12_345, :stat ],
    facility_identifier: [ 12_345, :fac_960 ]
  }.freeze

  NON_STRING_ATTRIBUTES.each do |attr, values|
    test "a non-String #{attr} is refused, never cast" do
      with_tenant(TENANT) do
        referral = build_referral
        values.each do |value|
          assert_refused_on(referral, attr, attr => value)
        end
      end
    end
  end

  # -- facility must match the referral's -------------------------------------------

  test "a missing or blank facility is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      [ nil, "" ].each do |value|
        assert_refused_on(referral, :facility_identifier, facility_identifier: value)
      end
    end
  end

  test "a well-formed facility that differs from the referral's is refused" do
    with_tenant(TENANT) do
      assert_refused_on(build_referral, :facility_identifier, facility_identifier: "fac_960_other")
    end
  end

  test "a free-text or oversized facility is refused without raising" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_nothing_raised do
        [ "Main St clinic", "fac 960", "a" * 65, INVALID_UTF8.dup ].each do |value|
          assert_refused_on(referral, :facility_identifier, facility_identifier: value)
        end
      end
    end
  end

  test "a referral with no facility never matches, even a request with no facility" do
    with_tenant(TENANT) do
      referral = build_referral_without_facility
      assert_nil referral.facility_identifier, "fixture: referral must have no facility"
      assert_refused_on(referral, :facility_identifier, facility_identifier: nil)
      assert_refused_on(referral, :facility_identifier, facility_identifier: FACILITY)
    end
  end

  # -- facility: could not determine vs determined no (round 3) ----------------

  def facility_error_types(request)
    request.errors.details[:facility_identifier].map { |detail| detail[:error] }
  end

  def assert_facility_undetermined(referral, **overrides)
    request = build_request(referral, **overrides)
    refute request.save, "#{overrides.inspect} should be refused"
    types = facility_error_types(request)
    assert_includes types, :referral_facility_undetermined, "got #{request.errors.details.inspect}"
    refute_includes types, :referral_facility_mismatch
    assert request.errors.full_messages_for(:facility_identifier).any? { |m| m.match?(/could not be determined/i) },
           "got #{request.errors.full_messages_for(:facility_identifier).inspect}"
    assert_equal 0, Corvid::ReferralFollowUpRequest.unscoped.count
  end

  test "a referral with no facility is undetermined, whatever the request carries" do
    with_tenant(TENANT) do
      referral = build_referral_without_facility
      assert_nil referral.facility_identifier, "fixture: referral must have no facility"
      [ nil, FACILITY ].each { |value| assert_facility_undetermined(referral, facility_identifier: value) }
    end
  end

  test "a referral whose facility is malformed is undetermined, whatever the request carries" do
    with_tenant(TENANT) do
      referral = build_referral
      referral.facility_identifier = "Main St clinic" # in memory only, not saved
      [ nil, FACILITY ].each { |value| assert_facility_undetermined(referral, facility_identifier: value) }
    end
  end

  test "differing well-formed facilities are determined to be a mismatch" do
    with_tenant(TENANT) do
      request = build_request(build_referral, facility_identifier: "fac_960_other")
      refute request.save
      types = facility_error_types(request)
      assert_includes types, :referral_facility_mismatch, "got #{request.errors.details.inspect}"
      refute_includes types, :referral_facility_undetermined
      assert request.errors.full_messages_for(:facility_identifier).any? { |m| m.match?(/does not match the referral's facility/i) },
             "got #{request.errors.full_messages_for(:facility_identifier).inspect}"
      assert_equal 0, Corvid::ReferralFollowUpRequest.unscoped.count
    end
  end

  test "could not determine and determined no are different error types" do
    refute_equal :referral_facility_undetermined, :referral_facility_mismatch
    with_tenant(TENANT) do
      undetermined = build_request(build_referral_without_facility)
      mismatch = build_request(build_referral("mm"), facility_identifier: "fac_960_other")
      [ undetermined, mismatch ].each { |r| refute r.valid? }
      refute_equal facility_error_types(undetermined), facility_error_types(mismatch)
    end
  end

  test "a request whose own facility is missing or malformed reports its own value, not the referral comparison" do
    with_tenant(TENANT) do
      referral = build_referral
      { nil => :blank, "" => :blank, 12_345 => :blank, "Main St clinic" => :invalid,
        INVALID_UTF8.dup => :invalid }.each do |value, expected|
        request = build_request(referral, facility_identifier: value)
        assert_nothing_raised { refute request.save }
        types = facility_error_types(request)
        assert_includes types, expected, "#{value.inspect}: got #{request.errors.details.inspect}"
        refute_includes types, :referral_facility_undetermined, value.inspect
        refute_includes types, :referral_facility_mismatch, value.inspect
        assert_equal 0, Corvid::ReferralFollowUpRequest.unscoped.count
      end
    end
  end

  test "matching well-formed facilities are saved" do
    with_tenant(TENANT) do
      request = create_request(build_referral)
      assert request.persisted?
      assert_empty request.errors[:facility_identifier]
    end
  end

  # -- tenant is checked as given, never cast (round 3) ---------------------------

  test "a non-String tenant is refused on tenant_identifier, never cast into validity" do
    with_tenant(TENANT) do
      referral = build_referral
      [ 12_345, :tnt_960 ].each do |value|
        assert_refused_on(referral, :tenant_identifier, tenant_identifier: value)
      end
    end
  end

  test "an invalid-UTF-8 tenant is a validation error, not an exception from valid?" do
    with_tenant(TENANT) do
      referral = build_referral
      bad = "tnt\xFF".dup.force_encoding("UTF-8")
      refute bad.valid_encoding?, "fixture: must be invalid UTF-8"
      request = build_request(referral, tenant_identifier: bad)
      assert_nothing_raised { request.valid? }
      refute request.valid?
      assert request.errors[:tenant_identifier].any?, "got #{request.errors.to_hash}"
      assert_nothing_raised { refute request.save }
      assert_equal 0, Corvid::ReferralFollowUpRequest.unscoped.count
    end
  end

  test "a whitespace-padded, empty, free-text or oversized tenant is refused without raising" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_nothing_raised do
        [ " tnt_960", "", "tenant 960", "t" * 65 ].each do |value|
          assert_refused_on(referral, :tenant_identifier, tenant_identifier: value)
        end
      end
    end
  end

  test "an explicitly given well-formed tenant is saved" do
    with_tenant(TENANT) do
      request = create_request(build_referral, tenant_identifier: TENANT)
      assert request.persisted?
      assert_equal TENANT, request.tenant_identifier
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

  test "the database rejects a missing or blank code token" do
    with_tenant(TENANT) do
      referral = build_referral
      %i[diagnosis_codes_token service_codes_token].each do |column|
        [ nil, "", "   " ].each do |value|
          assert_db_rejects do
            Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral, column => value) ])
          end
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

  # Shape checks at the database (insert_all bypasses model validation). Until
  # matching check constraints land, the rejection cases below fail and the
  # boundary acceptance cases pass.
  DB_REJECTED_TOKENS = [
    "99214", "A0428", "C50.911", "free text note here", "TX_ABC123", "t_ABC123", "abcde_X", "tx_",
    "tx_#{'A' * 129}", "tx_ABC_123", "tx_ABC 123", "tx_ABC.123", " tx_ABC123", "tx_ABC123 ", "tx_ABC123\n",
    "tx_ABC123\nextra"
  ].freeze

  DB_REJECTED_IDENTIFIERS = [
    "Dr Synthetic Treating", "front desk", "p" * 65, " pr_960", "pr_960 ", "pr_960\n"
  ].freeze

  DB_BOUNDARY_TOKENS = [
    "tx_A", "tx_#{'A' * 128}", "dxc_A", "dxc_#{'A' * 128}", "dx_01HK-8B7Z"
  ].freeze

  DB_BOUNDARY_IDENTIFIERS = [ "a", "p" * 64, "pr.960-treating_B" ].freeze

  test "the database rejects raw codes, free text and malformed vault tokens on insert_all" do
    with_tenant(TENANT) do
      referral = build_referral
      %i[service_codes_token diagnosis_codes_token].each do |column|
        DB_REJECTED_TOKENS.each do |value|
          assert_db_rejects do
            Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral, column => value) ])
          end
          assert_equal 0, Corvid::ReferralFollowUpRequest.count,
                         "#{column} #{value.inspect} should not be stored"
        end
      end
    end
  end

  test "the database rejects free-text or malformed identifiers on insert_all" do
    with_tenant(TENANT) do
      referral = build_referral
      %i[requesting_provider_identifier entered_by_identifier].each do |column|
        DB_REJECTED_IDENTIFIERS.each do |value|
          assert_db_rejects do
            Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral, column => value) ])
          end
          assert_equal 0, Corvid::ReferralFollowUpRequest.count,
                         "#{column} #{value.inspect} should not be stored"
        end
      end
    end
  end

  test "the database rejects free-text or malformed facility and tenant identifiers on insert_all" do
    with_tenant(TENANT) do
      referral = build_referral
      (DB_REJECTED_IDENTIFIERS + [ "", nil ]).each do |value|
        assert_db_rejects do
          Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral, facility_identifier: value) ])
        end
        assert_equal 0, Corvid::ReferralFollowUpRequest.count,
                       "facility_identifier #{value.inspect} should not be stored"
      end
      (DB_REJECTED_IDENTIFIERS + [ "" ]).each do |value|
        assert_db_rejects do
          Corvid::ReferralFollowUpRequest.unscoped.insert_all([ raw_row(referral, tenant_identifier: value) ])
        end
        assert_equal 0, Corvid::ReferralFollowUpRequest.unscoped.count,
                       "tenant_identifier #{value.inspect} should not be stored"
      end
    end
  end

  test "the database accepts vault tokens at shape boundaries on insert_all" do
    with_tenant(TENANT) do
      referral = build_referral
      %i[service_codes_token diagnosis_codes_token].each do |column|
        DB_BOUNDARY_TOKENS.each do |token|
          Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral, column => token) ])
          assert Corvid::ReferralFollowUpRequest.exists?(column => token),
                 "expected #{column} #{token.inspect} via insert_all"
        end
      end
    end
  end

  test "the database accepts identifiers at shape boundaries on insert_all" do
    with_tenant(TENANT) do
      referral = build_referral
      DB_BOUNDARY_IDENTIFIERS.each do |identifier|
        Corvid::ReferralFollowUpRequest.insert_all([
          raw_row(referral, requesting_provider_identifier: identifier, entered_by_identifier: identifier)
        ])
        assert Corvid::ReferralFollowUpRequest.exists?(requesting_provider_identifier: identifier,
                                                         entered_by_identifier: identifier),
               "expected identifier #{identifier.inspect} via insert_all"
      end
      DB_BOUNDARY_IDENTIFIERS.each do |identifier|
        Corvid::ReferralFollowUpRequest.insert_all([ raw_row(referral, facility_identifier: identifier) ])
        assert Corvid::ReferralFollowUpRequest.exists?(facility_identifier: identifier),
               "expected facility_identifier #{identifier.inspect} via insert_all"
      end
      DB_BOUNDARY_IDENTIFIERS.each do |identifier|
        Corvid::ReferralFollowUpRequest.unscoped.insert_all([ raw_row(referral, tenant_identifier: identifier) ])
        assert Corvid::ReferralFollowUpRequest.unscoped.exists?(tenant_identifier: identifier),
               "expected tenant_identifier #{identifier.inspect} via insert_all"
      end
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
      assert refused? { request.update!(diagnosis_codes_token: SERVICE_TOKEN) }, "update! should be refused"
      request.requesting_provider_identifier = "pr_960_other"
      assert refused? { request.save }, "save should be refused"

      fresh = Corvid::ReferralFollowUpRequest.find(request.id)
      assert_equal "routine", fresh.urgency
      assert_equal DIAGNOSIS_TOKEN, fresh.diagnosis_codes_token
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
