# frozen_string_literal: true

require "test_helper"

# corvid#963, review round 2 on PR #1111:
# - the patient search runs once per whitespace word of the name with no
#   bound, so a 3000-word name makes 3000 adapter searches. A name with more
#   than MAX_PATIENT_NAME_WORDS words, or longer than
#   MAX_PATIENT_NAME_LENGTH characters, is not a usable request: it answers
#   could_not_determine / incomplete_request without calling the adapter.
# - FHIR name search treats a comma as an OR separator, and a display name
#   can be "Quill, Testy". Words sent to the adapter are split on whitespace
#   and commas, never contain a comma, and empty pieces are dropped.
class Corvid::CoverageConfirmationPatientSearchRound2Test < ActiveSupport::TestCase
  TENANT = "tnt_963"
  FACILITY = "fac_963"
  SERVICE = "SVC963"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)
  SERVICE_DATE = Date.new(2026, 7, 15)
  AUTH = "AUTH-963-0001"
  PATIENT_A = "pat_963_a"
  PATIENT_B = "pat_963_b"
  DOB = Date.new(1980, 3, 14)
  COMMA_NAME = "Quill, Testy"
  SERVICE_CLASS = Corvid::CoverageConfirmationService

  # Counts and records every search it forwards to the wrapped adapter.
  class CountingAdapter
    attr_reader :queries

    def initialize(inner)
      @inner = inner
      @queries = []
    end

    def calls = @queries.size

    def search_patients(query)
      @queries << query
      @inner.search_patients(query)
    end
  end

  setup do
    @mock = Corvid::Adapters::MockAdapter.new
    @adapter = CountingAdapter.new(@mock)
  end

  def make_referral(patient: PATIENT_A)
    Corvid::TenantContext.with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: patient, facility_identifier: FACILITY, status: "active")
      referral = Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY, status: "authorized", authorization_number: AUTH
      )
      Corvid::PrcReferralServiceLine.create!(
        prc_referral: referral, facility_identifier: FACILITY, service_code: SERVICE,
        service_from: FROM, service_through: THROUGH
      )
      referral
    end
  end

  def confirm(**overrides)
    SERVICE_CLASS.new(tenant: TENANT, adapter: @adapter).confirm(
      **{ requested_by: "usr_963_clerk", requesting_organization: "org_963_facility",
          service_code: SERVICE, service_date: SERVICE_DATE, date_of_birth: DOB }.merge(overrides)
    )
  end

  def answer_of(result) = [ result.answer, result.reason ]

  def audits = Corvid::CoverageConfirmation.unscoped.order(:id).to_a

  # Distinct alphabetic words, so none collapses into another by case.
  def words(count)
    ("aa".."zzz").first(count).map { |suffix| "Quill#{suffix}" }
  end

  def assert_unusable_name(name, label)
    result = confirm(patient_name: name)

    assert_equal [ :could_not_determine, :incomplete_request ], answer_of(result), label
    assert_nil result.authorization_number
    assert_equal 0, @adapter.calls, "#{label}: the adapter was searched #{@adapter.calls} times"
    rows = audits
    assert_equal 1, rows.size, "#{label}: exactly one audit row"
    assert_equal "patient_and_date_of_birth", rows.first.lookup_method
    assert_equal "could_not_determine", rows.first.answer
    assert_equal "incomplete_request", rows.first.reason
  end

  # -- B. bounded patient name ---------------------------------------------------

  test "the bounds are 8 words and 200 characters" do
    assert_equal 8, SERVICE_CLASS::MAX_PATIENT_NAME_WORDS
    assert_equal 200, SERVICE_CLASS::MAX_PATIENT_NAME_LENGTH
  end

  test "a name with one word more than MAX_PATIENT_NAME_WORDS is incomplete_request and never searched" do
    name = words(SERVICE_CLASS::MAX_PATIENT_NAME_WORDS + 1).join(" ")
    assert_operator name.length, :<=, SERVICE_CLASS::MAX_PATIENT_NAME_LENGTH

    assert_unusable_name name, "#{SERVICE_CLASS::MAX_PATIENT_NAME_WORDS + 1} words"
  end

  test "a 3000-word name is incomplete_request and never searched" do
    assert_unusable_name words(3000).join(" "), "3000 words"
  end

  test "a name longer than MAX_PATIENT_NAME_LENGTH is incomplete_request and never searched" do
    name = "Quill " + ("T" * SERVICE_CLASS::MAX_PATIENT_NAME_LENGTH)
    assert_operator name.split.size, :<=, SERVICE_CLASS::MAX_PATIENT_NAME_WORDS

    assert_unusable_name name, "#{name.length} characters"
  end

  test "comma-separated pieces count towards MAX_PATIENT_NAME_WORDS" do
    name = words(SERVICE_CLASS::MAX_PATIENT_NAME_WORDS + 1).join(",")

    assert_unusable_name name, "#{SERVICE_CLASS::MAX_PATIENT_NAME_WORDS + 1} comma-separated words"
  end

  test "guard: a name of exactly MAX_PATIENT_NAME_WORDS words is still searched" do
    name = words(SERVICE_CLASS::MAX_PATIENT_NAME_WORDS).join(" ")
    @mock.add_patient(PATIENT_A, display_name: name, dob: DOB)
    make_referral(patient: PATIENT_A)

    result = confirm(patient_name: name)

    assert_operator @adapter.calls, :>, 0, "the adapter was never searched"
    assert_operator @adapter.calls, :<=, SERVICE_CLASS::MAX_PATIENT_NAME_WORDS
    assert_equal [ :covered, :authorized ], answer_of(result)
    assert_equal 1, audits.size
  end

  test "guard: a name of exactly MAX_PATIENT_NAME_LENGTH characters is still searched" do
    name = "Quill " + ("T" * (SERVICE_CLASS::MAX_PATIENT_NAME_LENGTH - 6))
    assert_equal SERVICE_CLASS::MAX_PATIENT_NAME_LENGTH, name.length

    result = confirm(patient_name: name)

    assert_operator @adapter.calls, :>, 0, "the adapter was never searched"
    assert_equal [ :could_not_determine, :no_record ], answer_of(result)
  end

  # -- C. commas never reach the adapter -------------------------------------------

  test "a comma name and a second patient normalising to it answer ambiguous_match with no comma searched" do
    @mock.add_patient(PATIENT_A, display_name: COMMA_NAME, dob: DOB)
    @mock.add_patient(PATIENT_B, display_name: "Quill,  Testy", dob: DOB)
    make_referral(patient: PATIENT_A)

    result = confirm(patient_name: COMMA_NAME)

    assert_equal [ :could_not_determine, :ambiguous_match ], answer_of(result)
    assert_nil result.authorization_number
    assert @adapter.queries.none? { |q| q.include?(",") }, "searched with a comma: #{@adapter.queries.inspect}"
    assert_equal 1, audits.size
  end

  test "a single comma-named patient with an authorized referral answers covered with no comma searched" do
    @mock.add_patient(PATIENT_A, display_name: COMMA_NAME, dob: DOB)
    make_referral(patient: PATIENT_A)

    result = confirm(patient_name: COMMA_NAME)

    assert_equal [ :covered, :authorized ], answer_of(result)
    assert_equal AUTH, result.authorization_number
    assert @adapter.queries.none? { |q| q.include?(",") }, "searched with a comma: #{@adapter.queries.inspect}"
    assert_equal 1, audits.size
  end

  test "the words searched are split on whitespace and commas with empty pieces dropped" do
    confirm(patient_name: " Quill ,, Testy,\tQuill , ")

    assert_equal %w[Quill Testy], @adapter.queries
  end
end
