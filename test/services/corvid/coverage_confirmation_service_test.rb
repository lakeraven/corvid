# frozen_string_literal: true

require "test_helper"

# corvid#963: an outside facility confirms PRC coverage for a planned service.
# Answers covered, pending, not covered or could-not-determine. Missing or
# unknown data fails closed and says whether the result is could-not-determine
# or determined-no. Minimum necessary only; every confirmation is audited.
class Corvid::CoverageConfirmationServiceTest < ActiveSupport::TestCase
  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"
  FACILITY = "fac_963"
  FACILITY_B = "fac_963_b"

  SERVICE = "SVC963"
  OTHER_SERVICE = "SVC964"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)
  SERVICE_DATE = Date.new(2026, 7, 15)

  AUTH = "AUTH-963-0001"
  PATIENT = "pat_963_a"
  PATIENT_NAME = "Testy Quill"
  DOB = Date.new(1980, 3, 14)

  REQUESTED_BY = "usr_963_clerk"
  REQUESTING_ORG = "org_963_facility"

  IN_REVIEW_STATUSES = %w[
    submitted eligibility_review management_approval alternate_resource_review
    priority_assignment committee_review exception_review
  ].freeze

  # Wraps the mock adapter and records each call.
  class RecordingAdapter
    attr_reader :calls

    def initialize(inner)
      @inner = inner
      @calls = []
    end

    def search_patients(query)
      @calls << :search_patients
      @inner.search_patients(query)
    end

    def method_missing(name, *args, **kwargs, &block)
      @calls << name
      @inner.public_send(name, *args, **kwargs, &block)
    end

    def respond_to_missing?(name, include_private = false)
      @inner.respond_to?(name, include_private) || super
    end
  end

  class RaisingAdapter
    def search_patients(_query)
      raise StandardError, "adapter unavailable"
    end
  end

  setup do
    @adapter = Corvid::Adapters::MockAdapter.new
  end

  # -- builders ---------------------------------------------------------------

  def add_patient(identifier = PATIENT, name: PATIENT_NAME, dob: DOB)
    @adapter.add_patient(identifier, display_name: name, dob: dob)
  end

  def make_case(tenant: TENANT, facility: FACILITY, patient: PATIENT)
    Corvid::TenantContext.with_tenant(tenant) do
      Corvid::Case.create!(patient_identifier: patient, facility_identifier: facility)
    end
  end

  # Builds a referral with service lines given as [code, from, through].
  def make_referral(status: "authorized", auth: AUTH, tenant: TENANT, facility: FACILITY,
                    patient: PATIENT, kase: nil, lines: [ [ SERVICE, FROM, THROUGH ] ])
    kase ||= make_case(tenant: tenant, facility: facility, patient: patient)
    Corvid::TenantContext.with_tenant(tenant) do
      referral = Corvid::PrcReferral.create!(
        case: kase,
        referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: facility,
        status: status,
        authorization_number: auth
      )
      lines.each do |code, from, through|
        Corvid::PrcReferralServiceLine.create!(
          prc_referral: referral,
          facility_identifier: facility,
          service_code: code,
          service_from: from,
          service_through: through
        )
      end
      referral
    end
  end

  def service(tenant: TENANT, adapter: @adapter, facility: nil)
    Corvid::CoverageConfirmationService.new(tenant: tenant, adapter: adapter, facility: facility)
  end

  def confirm(svc = service, **overrides)
    svc.confirm(**{
      requested_by: REQUESTED_BY,
      requesting_organization: REQUESTING_ORG,
      service_code: SERVICE,
      service_date: SERVICE_DATE
    }.merge(overrides))
  end

  def confirm_by_auth(svc = service, **overrides)
    confirm(svc, authorization_number: AUTH, **overrides)
  end

  def confirm_by_patient(svc = service, **overrides)
    confirm(svc, patient_name: PATIENT_NAME, date_of_birth: DOB, **overrides)
  end

  def audit_rows
    Corvid::CoverageConfirmation.unscoped.order(:id).to_a
  end

  def audit_count
    Corvid::CoverageConfirmation.unscoped.count
  end

  def last_audit
    Corvid::CoverageConfirmation.unscoped.order(:id).last
  end

  def assert_answer(result, answer, reason)
    assert_equal answer, result.answer, "answer (reason was #{result.reason.inspect})"
    assert_equal reason, result.reason
  end

  def assert_could_not_determine(result, reason)
    assert_answer(result, :could_not_determine, reason)
    assert_nil result.authorization_number
  end

  # -- constructor ------------------------------------------------------------

  test "blank tenant raises MissingTenantContextError" do
    [ nil, "", "   " ].each do |blank|
      assert_raises(Corvid::MissingTenantContextError) { service(tenant: blank) }
    end
  end

  test "blank tenant is never filled from TenantContext" do
    with_tenant(TENANT) do
      assert_raises(Corvid::MissingTenantContextError) { service(tenant: nil) }
    end
  end

  # -- result shape -----------------------------------------------------------

  test "result is a CoverageConfirmationResult Data with exactly answer, reason, authorization_number" do
    make_referral
    result = confirm_by_auth

    assert_kind_of Corvid::CoverageConfirmationResult, result
    assert_kind_of Data, result
    assert_equal %i[answer reason authorization_number], result.to_h.keys
    assert_kind_of Symbol, result.answer
    assert_kind_of Symbol, result.reason
  end

  # -- caller -----------------------------------------------------------------

  test "blank requested_by raises ArgumentError, writes no audit row and makes no adapter call" do
    recording = RecordingAdapter.new(@adapter)
    add_patient
    make_referral
    [ nil, "", "   " ].each do |blank|
      assert_raises(ArgumentError) do
        confirm_by_patient(service(adapter: recording), requested_by: blank)
      end
    end
    assert_equal 0, audit_count
    assert_empty recording.calls
  end

  test "blank requesting_organization raises ArgumentError, writes no audit row and makes no adapter call" do
    recording = RecordingAdapter.new(@adapter)
    add_patient
    make_referral
    [ nil, "", "   " ].each do |blank|
      assert_raises(ArgumentError) do
        confirm_by_patient(service(adapter: recording), requesting_organization: blank)
      end
    end
    assert_equal 0, audit_count
    assert_empty recording.calls
  end

  test "ArgumentError message does not echo any input" do
    err = assert_raises(ArgumentError) do
      confirm(requested_by: "  ", requesting_organization: "org_963_echo",
        authorization_number: AUTH, patient_name: PATIENT_NAME, date_of_birth: DOB)
    end
    [ "org_963_echo", AUTH, PATIENT_NAME, DOB.iso8601, SERVICE ].each do |input|
      refute_includes err.message, input
    end

    err = assert_raises(ArgumentError) do
      confirm(requested_by: "usr_963_echo", requesting_organization: nil, authorization_number: AUTH)
    end
    [ "usr_963_echo", AUTH, SERVICE ].each do |input|
      refute_includes err.message, input
    end
  end

  # -- request shape ----------------------------------------------------------

  test "neither lookup path answers incomplete_request with lookup_method unspecified" do
    make_referral
    result = confirm
    assert_could_not_determine(result, :incomplete_request)
    assert_equal 1, audit_count
    assert_equal "unspecified", last_audit.lookup_method
  end

  test "both lookup paths answers incomplete_request with lookup_method unspecified" do
    add_patient
    make_referral
    result = confirm(authorization_number: AUTH, patient_name: PATIENT_NAME, date_of_birth: DOB)
    assert_could_not_determine(result, :incomplete_request)
    assert_equal 1, audit_count
    assert_equal "unspecified", last_audit.lookup_method
  end

  test "patient name without date of birth answers incomplete_request" do
    add_patient
    make_referral
    result = confirm(patient_name: PATIENT_NAME)
    assert_could_not_determine(result, :incomplete_request)
    assert_equal "unspecified", last_audit.lookup_method
  end

  test "date of birth without patient name answers incomplete_request" do
    add_patient
    make_referral
    result = confirm(date_of_birth: DOB)
    assert_could_not_determine(result, :incomplete_request)
    assert_equal "unspecified", last_audit.lookup_method
  end

  test "blank authorization number and no patient path answers incomplete_request" do
    make_referral
    result = confirm(authorization_number: "   ")
    assert_could_not_determine(result, :incomplete_request)
    assert_equal "unspecified", last_audit.lookup_method
  end

  test "blank service_code answers incomplete_request and audits a nil service_code" do
    make_referral
    [ nil, "", "  " ].each do |blank|
      result = confirm_by_auth(service_code: blank)
      assert_could_not_determine(result, :incomplete_request)
      assert_nil last_audit.service_code
    end
    assert_equal 3, audit_count
  end

  test "service_date that is not a Date answers incomplete_request and audits a nil service_date" do
    make_referral
    [ nil, SERVICE_DATE.iso8601, Time.utc(2026, 7, 15, 12) ].each do |bad|
      result = confirm_by_auth(service_date: bad)
      assert_could_not_determine(result, :incomplete_request)
      assert_nil last_audit.service_date
    end
    assert_equal 3, audit_count
  end

  test "date_of_birth that is not a Date answers incomplete_request" do
    add_patient
    make_referral
    [ DOB.iso8601, Time.utc(1980, 3, 14), 19_800_314 ].each do |bad|
      result = confirm(patient_name: PATIENT_NAME, date_of_birth: bad)
      assert_could_not_determine(result, :incomplete_request)
    end
    assert_equal 3, audit_count
  end

  # -- authorization path -----------------------------------------------------

  test "authorized referral with a matching service line answers covered with the authorization number" do
    referral = make_referral
    result = confirm_by_auth
    assert_answer(result, :covered, :authorized)
    assert_equal AUTH, result.authorization_number

    row = last_audit
    assert_equal 1, audit_count
    assert_equal "authorization_number", row.lookup_method
    assert_equal referral.id, row.prc_referral_id
  end

  test "authorization number input is stripped before lookup" do
    make_referral
    result = confirm(authorization_number: "  #{AUTH}  ")
    assert_answer(result, :covered, :authorized)
    assert_equal AUTH, result.authorization_number
  end

  test "unknown authorization number answers no_record" do
    make_referral
    result = confirm(authorization_number: "AUTH-963-9999")
    assert_could_not_determine(result, :no_record)
    assert_nil last_audit.prc_referral_id
  end

  test "authorization number on more than one referral answers ambiguous_match" do
    make_referral(patient: "pat_963_a")
    make_referral(patient: "pat_963_b")
    result = confirm_by_auth
    assert_could_not_determine(result, :ambiguous_match)
    assert_nil last_audit.prc_referral_id
  end

  # -- service and date matching ----------------------------------------------

  test "service date on the first and last day of the span answers covered" do
    make_referral
    assert_answer(confirm_by_auth(service_date: FROM), :covered, :authorized)
    assert_answer(confirm_by_auth(service_date: THROUGH), :covered, :authorized)
  end

  test "service date one day after service_through answers no_matching_service" do
    make_referral
    result = confirm_by_auth(service_date: THROUGH + 1)
    assert_could_not_determine(result, :no_matching_service)
  end

  test "service date one day before service_from answers no_matching_service" do
    make_referral
    result = confirm_by_auth(service_date: FROM - 1)
    assert_could_not_determine(result, :no_matching_service)
  end

  test "authorized referral with no service lines answers no_matching_service" do
    make_referral(lines: [])
    result = confirm_by_auth
    assert_could_not_determine(result, :no_matching_service)
  end

  test "service code not on the authorization answers no_matching_service" do
    make_referral
    result = confirm_by_auth(service_code: OTHER_SERVICE)
    assert_could_not_determine(result, :no_matching_service)
  end

  test "lowercase and whitespace service code input still matches" do
    make_referral
    result = confirm_by_auth(service_code: "  #{SERVICE.downcase} ")
    assert_answer(result, :covered, :authorized)
    assert_equal SERVICE, last_audit.service_code
  end

  test "stored service code is compared case-insensitively" do
    make_referral(lines: [ [ SERVICE.downcase, FROM, THROUGH ] ])
    result = confirm_by_auth
    assert_answer(result, :covered, :authorized)
  end

  test "matching line among several on the referral answers covered" do
    make_referral(lines: [ [ OTHER_SERVICE, FROM, THROUGH ], [ SERVICE, SERVICE_DATE, SERVICE_DATE ] ])
    assert_answer(confirm_by_auth, :covered, :authorized)
  end

  # -- status combination -----------------------------------------------------

  test "in-review referral answers pending in_review without an authorization number" do
    make_referral(status: "committee_review")
    result = confirm_by_auth
    assert_answer(result, :pending, :in_review)
    assert_nil result.authorization_number
  end

  test "every in-review status answers pending" do
    IN_REVIEW_STATUSES.each_with_index do |status, i|
      auth = "AUTH-963-P#{i}"
      make_referral(status: status, auth: auth, patient: "pat_963_p#{i}")
      result = confirm(authorization_number: auth)
      assert_answer(result, :pending, :in_review)
      assert_nil result.authorization_number, status
    end
  end

  test "denied referral answers not_covered denied" do
    make_referral(status: "denied")
    result = confirm_by_auth
    assert_answer(result, :not_covered, :denied)
    assert_nil result.authorization_number
  end

  test "deferred referral answers not_covered deferred" do
    make_referral(status: "deferred")
    result = confirm_by_auth
    assert_answer(result, :not_covered, :deferred)
    assert_nil result.authorization_number
  end

  test "draft referral answers not_in_review" do
    make_referral(status: "draft")
    assert_could_not_determine(confirm_by_auth, :not_in_review)
  end

  test "cancelled referral answers not_in_review" do
    make_referral(status: "cancelled")
    assert_could_not_determine(confirm_by_auth, :not_in_review)
  end

  test "authorized and denied both matching on the patient path answers contradictory" do
    add_patient
    kase = make_case
    make_referral(kase: kase, status: "authorized", auth: AUTH)
    make_referral(kase: kase, status: "denied", auth: nil)
    result = confirm_by_patient
    assert_could_not_determine(result, :contradictory)
    assert_nil last_audit.prc_referral_id
  end

  test "authorized and deferred both matching answers contradictory" do
    add_patient
    kase = make_case
    make_referral(kase: kase, status: "authorized", auth: AUTH)
    make_referral(kase: kase, status: "deferred", auth: nil)
    assert_could_not_determine(confirm_by_patient, :contradictory)
  end

  test "authorized and in-review both matching answers covered" do
    add_patient
    kase = make_case
    make_referral(kase: kase, status: "authorized", auth: AUTH)
    make_referral(kase: kase, status: "submitted", auth: nil)
    result = confirm_by_patient
    assert_answer(result, :covered, :authorized)
    assert_equal AUTH, result.authorization_number
  end

  test "in-review and denied both matching answers pending" do
    add_patient
    kase = make_case
    make_referral(kase: kase, status: "eligibility_review", auth: nil)
    make_referral(kase: kase, status: "denied", auth: nil)
    assert_answer(confirm_by_patient, :pending, :in_review)
  end

  test "denied and deferred both matching answers not_covered denied" do
    add_patient
    kase = make_case
    make_referral(kase: kase, status: "deferred", auth: nil)
    make_referral(kase: kase, status: "denied", auth: nil)
    assert_answer(confirm_by_patient, :not_covered, :denied)
  end

  test "authorized and draft both matching answers covered; the draft is ignored" do
    add_patient
    kase = make_case
    make_referral(kase: kase, status: "authorized", auth: AUTH)
    make_referral(kase: kase, status: "draft", auth: nil)
    assert_answer(confirm_by_patient, :covered, :authorized)
  end

  test "non-matching denied referral does not make a matching authorization contradictory" do
    add_patient
    kase = make_case
    make_referral(kase: kase, status: "authorized", auth: AUTH)
    make_referral(kase: kase, status: "denied", auth: nil, lines: [ [ OTHER_SERVICE, FROM, THROUGH ] ])
    assert_answer(confirm_by_patient, :covered, :authorized)
  end

  test "authorized referral with a blank authorization number answers incomplete_authorization" do
    [ nil, "", "   " ].each_with_index do |blank, i|
      patient = "pat_963_blank#{i}"
      name = "Testy Blank#{i}"
      add_patient(patient, name: name)
      make_referral(status: "authorized", auth: blank, patient: patient)
      result = confirm(patient_name: name, date_of_birth: DOB)
      assert_could_not_determine(result, :incomplete_authorization)
    end
  end

  test "two matching authorized referrals with different numbers answer ambiguous_match" do
    add_patient
    kase = make_case
    make_referral(kase: kase, status: "authorized", auth: AUTH)
    make_referral(kase: kase, status: "authorized", auth: "AUTH-963-0002")
    result = confirm_by_patient
    assert_could_not_determine(result, :ambiguous_match)
  end

  test "two matching authorized referrals with the same number answer covered" do
    add_patient
    kase = make_case
    make_referral(kase: kase, status: "authorized", auth: AUTH)
    make_referral(kase: kase, status: "authorized", auth: AUTH)
    result = confirm_by_patient
    assert_answer(result, :covered, :authorized)
    assert_equal AUTH, result.authorization_number
  end

  # -- patient path -----------------------------------------------------------

  test "patient path with an authorized matching referral answers covered" do
    add_patient
    referral = make_referral
    result = confirm_by_patient
    assert_answer(result, :covered, :authorized)
    assert_equal AUTH, result.authorization_number
    assert_equal "patient_and_date_of_birth", last_audit.lookup_method
    assert_equal referral.id, last_audit.prc_referral_id
  end

  test "patient name is compared after squish and downcase" do
    add_patient
    make_referral
    result = confirm(patient_name: "  testy   QUILL ", date_of_birth: DOB)
    assert_answer(result, :covered, :authorized)
  end

  test "adapter dob as an ISO string matches" do
    add_patient(dob: DOB.iso8601)
    make_referral
    assert_answer(confirm_by_patient, :covered, :authorized)
  end

  test "unparseable adapter dob is not a match" do
    add_patient(dob: "not-a-date")
    make_referral
    assert_could_not_determine(confirm_by_patient, :no_record)
  end

  test "nil adapter dob is not a match" do
    add_patient(dob: nil)
    make_referral
    assert_could_not_determine(confirm_by_patient, :no_record)
  end

  test "patient whose display name only contains the input answers no_record" do
    add_patient(name: "#{PATIENT_NAME}son")
    make_referral
    assert_could_not_determine(confirm_by_patient, :no_record)
  end

  test "input that is only a substring of the display name answers no_record" do
    add_patient
    make_referral
    assert_could_not_determine(confirm(patient_name: "Testy", date_of_birth: DOB), :no_record)
  end

  test "date of birth mismatch answers no_record" do
    add_patient
    make_referral
    assert_could_not_determine(confirm(patient_name: PATIENT_NAME, date_of_birth: DOB + 1), :no_record)
  end

  test "patient with no cases answers no_record" do
    add_patient
    assert_could_not_determine(confirm_by_patient, :no_record)
  end

  test "patient with a case but no referrals answers no_record" do
    add_patient
    make_case
    assert_could_not_determine(confirm_by_patient, :no_record)
  end

  test "two same-named same-DOB patients answer ambiguous_match and reveal nothing about who matched" do
    add_patient("pat_963_a")
    add_patient("pat_963_b")
    make_referral(patient: "pat_963_a", auth: AUTH)
    make_referral(patient: "pat_963_b", auth: "AUTH-963-0002")

    result = confirm_by_patient
    assert_could_not_determine(result, :ambiguous_match)

    revealed = result.to_h.values.map(&:to_s).join(" ")
    [ "pat_963_a", "pat_963_b", AUTH, "AUTH-963-0002" ].each do |secret|
      refute_includes revealed, secret
    end
    row = last_audit
    assert_nil row.prc_referral_id
    row.attributes.each_value do |value|
      [ "pat_963_a", "pat_963_b" ].each { |id| refute_includes value.to_s, id }
    end
  end

  test "adapter raising answers lookup_failed" do
    make_referral
    result = confirm_by_patient(service(adapter: RaisingAdapter.new))
    assert_could_not_determine(result, :lookup_failed)
    assert_equal 1, audit_count
    assert_equal "could_not_determine", last_audit.answer
    assert_equal "lookup_failed", last_audit.reason
  end

  # -- audit ------------------------------------------------------------------

  test "audit row records the request and the answer" do
    make_referral
    svc = service(facility: FACILITY)
    confirm_by_auth(svc, service_code: " svc963 ")

    assert_equal 1, audit_count
    row = last_audit
    assert_equal TENANT, row.tenant_identifier
    assert_equal FACILITY, row.facility_identifier
    assert_equal REQUESTED_BY, row.requested_by_identifier
    assert_equal REQUESTING_ORG, row.requesting_organization_identifier
    assert_equal "authorization_number", row.lookup_method
    assert_equal SERVICE, row.service_code
    assert_equal SERVICE_DATE, row.service_date
    assert_equal "covered", row.answer
    assert_equal "authorized", row.reason
  end

  test "audit row facility is nil when the service has no facility" do
    make_referral
    confirm_by_auth
    assert_nil last_audit.facility_identifier
  end

  test "every answer writes exactly one audit row" do
    add_patient
    make_referral
    confirm_by_auth
    confirm_by_patient
    confirm(authorization_number: "AUTH-963-9999")
    confirm
    confirm_by_auth(service_date: THROUGH + 1)
    confirm_by_patient(service(adapter: RaisingAdapter.new))
    assert_equal 6, audit_count
    assert_equal %w[covered covered could_not_determine could_not_determine could_not_determine could_not_determine],
      audit_rows.map(&:answer)
  end

  test "no audit attribute contains the patient name, DOB or authorization number" do
    add_patient
    make_referral
    confirm_by_auth
    confirm_by_patient
    confirm(authorization_number: AUTH, patient_name: PATIENT_NAME, date_of_birth: DOB)
    confirm(authorization_number: "AUTH-963-9999")

    assert_equal 4, audit_count
    audit_rows.each do |row|
      row.attributes.each do |name, value|
        text = value.to_s
        refute_includes text, PATIENT_NAME, name
        refute_includes text.downcase, PATIENT_NAME.downcase, name
        refute_includes text, DOB.iso8601, name
        refute_includes text, AUTH, name
        refute_includes text, "AUTH-963-9999", name
      end
    end
  end

  test "if the audit row cannot be written, confirm raises and returns no answer" do
    make_referral
    connection = ActiveRecord::Base.connection
    connection.execute(<<~SQL)
      CREATE FUNCTION corvid_test_963_refuse_audit() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'audit write refused for test';
      END;
      $$ LANGUAGE plpgsql;
    SQL
    connection.execute(<<~SQL)
      CREATE TRIGGER corvid_test_963_refuse_audit
      BEFORE INSERT ON corvid_coverage_confirmations
      FOR EACH ROW EXECUTE FUNCTION corvid_test_963_refuse_audit();
    SQL

    result = nil
    assert_raises(StandardError) { result = confirm_by_auth }
    assert_nil result
  end

  test "log output during confirm contains no patient name, DOB or authorization number" do
    add_patient
    make_referral

    log_io = StringIO.new
    capture = ActiveSupport::Logger.new(log_io)
    capture.level = Logger::DEBUG
    original_rails_logger = Rails.logger
    original_ar_logger = ActiveRecord::Base.logger
    Rails.logger = capture
    ActiveRecord::Base.logger = capture
    begin
      confirm_by_auth
      confirm_by_patient
      confirm(authorization_number: AUTH, patient_name: PATIENT_NAME, date_of_birth: DOB)
      confirm_by_patient(service(adapter: RaisingAdapter.new))
    ensure
      Rails.logger = original_rails_logger
      ActiveRecord::Base.logger = original_ar_logger
    end

    log_text = log_io.string
    refute_includes log_text, PATIENT_NAME
    refute_includes log_text.downcase, PATIENT_NAME.downcase
    refute_includes log_text, DOB.iso8601
    refute_includes log_text, AUTH
  end

  # -- tenant isolation -------------------------------------------------------

  test "works with TenantContext unset" do
    make_referral
    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_answer(confirm_by_auth, :covered, :authorized)
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  test "works with TenantContext set to the same tenant" do
    make_referral
    with_tenant(TENANT) do
      assert_answer(confirm_by_auth, :covered, :authorized)
    end
  end

  test "ambient TenantContext for a different tenant raises CrossTenantAccessError" do
    make_referral
    with_tenant(OTHER_TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) { confirm_by_auth }
    end
  end

  test "authorization number that exists only in another tenant answers no_record" do
    make_referral(tenant: OTHER_TENANT)
    assert_could_not_determine(confirm_by_auth, :no_record)
    with_tenant(TENANT) do
      assert_could_not_determine(confirm_by_auth, :no_record)
    end
    assert_equal [ TENANT, TENANT ], audit_rows.map(&:tenant_identifier)
  end

  test "another tenant's referral with the same authorization number does not make the match ambiguous" do
    make_referral(tenant: TENANT)
    make_referral(tenant: OTHER_TENANT)
    assert_answer(confirm_by_auth, :covered, :authorized)
  end

  test "another tenant's case for the same patient never contributes on the patient path" do
    add_patient
    make_referral(tenant: OTHER_TENANT)
    assert_could_not_determine(confirm_by_patient, :no_record)
    with_tenant(TENANT) do
      assert_could_not_determine(confirm_by_patient, :no_record)
    end
  end

  test "another tenant's denied referral for the same patient does not make the answer contradictory" do
    add_patient
    make_referral(tenant: TENANT, status: "authorized")
    make_referral(tenant: OTHER_TENANT, status: "denied", auth: nil)
    assert_answer(confirm_by_patient, :covered, :authorized)
  end

  test "a service line in another tenant never contributes" do
    referral = make_referral(lines: [])
    now = Time.current
    Corvid::PrcReferralServiceLine.insert_all([
      {
        tenant_identifier: OTHER_TENANT,
        facility_identifier: FACILITY,
        prc_referral_id: referral.id,
        service_code: SERVICE,
        service_from: FROM,
        service_through: THROUGH,
        created_at: now,
        updated_at: now
      }
    ])
    assert_could_not_determine(confirm_by_auth, :no_matching_service)
    with_tenant(TENANT) do
      assert_could_not_determine(confirm_by_auth, :no_matching_service)
    end
  end

  test "with a facility, referrals in another facility of the same tenant do not contribute" do
    make_referral(facility: FACILITY_B)
    result = confirm_by_auth(service(facility: FACILITY))
    assert_could_not_determine(result, :no_record)
    assert_equal FACILITY, last_audit.facility_identifier
  end

  # Owner ruling on corvid#963: a facility filter never turns a tenant-wide contradictory lookup into covered.
  test "with a facility, another facility's denied referral for the same patient keeps the answer contradictory" do
    add_patient
    make_referral(facility: FACILITY, status: "authorized")
    make_referral(facility: FACILITY_B, status: "denied", auth: nil)
    assert_could_not_determine(confirm_by_patient(service(facility: FACILITY)), :contradictory)
  end

  test "with a facility, a referral in that facility answers covered" do
    make_referral(facility: FACILITY)
    assert_answer(confirm_by_auth(service(facility: FACILITY)), :covered, :authorized)
  end
end
