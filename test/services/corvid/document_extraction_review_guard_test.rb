# frozen_string_literal: true

require "test_helper"
require "pp"
require_relative "../../support/fixed_document_extractor"

# corvid#398 gate round 1: ingest refuses out-of-range and duplicate fields
# and a nil referral; the candidate facility comes from the stored referral;
# correct refuses before vaulting when the row is no longer pending and never
# leaks a vault error message; review and listing refuse a conflicting
# ambient tenant and anything that is not an ExtractionCandidate; Field
# keeps its value out of pretty_inspect and JSON.
class Corvid::DocumentExtractionReviewGuardTest < ActiveSupport::TestCase
  TENANT = "tnt_398_sg"
  FACILITY = "fac_398_sg"
  OTHER_FACILITY = "fac_398_sg_other"
  STAFF = "staff_398_sg"
  DOC = "doc_398_sg"
  SECRET = "SYNTHETIC_GUARD_VALUE_398"

  class CountingVault
    attr_reader :texts

    def initialize(raise_with: nil)
      @texts = []
      @raise_with = raise_with
    end

    def store(case_token:, kind:, text:)
      @texts << text
      raise RuntimeError, "#{@raise_with} #{text}" if @raise_with

      "tok_398_sg_#{@texts.size}"
    end
  end

  setup { Corvid::TenantContext.reset! }
  teardown { Corvid::TenantContext.reset! }

  def referral(suffix = "a", facility: FACILITY)
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_398_sg_#{suffix}", facility_identifier: facility)
      Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_398_sg_#{suffix}", facility_identifier: facility)
    end
  end

  def field(name, value = SECRET, **rest)
    Corvid::DocumentExtractor::Field.new(
      field: name, value: value, page: 1, span_start: 0, span_end: 4, confidence: 0.5,
      extractor_version: "ext_398_v1", **rest
    )
  end

  def service(fields = [ field("invoice_number") ], vault: CountingVault.new, facility: nil)
    Corvid::DocumentExtractionReview.new(
      tenant: TENANT, facility: facility, extractor: FixedDocumentExtractor.new(fields), vault: vault
    )
  end

  def ingest(svc, ref)
    svc.ingest(referral: ref, document_kind: "invoice", document_token: DOC)
  end

  test "an out-of-range page from the extractor is ExtractionRefused with no rows" do
    ref = referral
    assert_raises(Corvid::DocumentExtractionReview::ExtractionRefused) do
      ingest(service([ field("invoice_number", page: 2**40) ]), ref)
    end
    assert_equal 0, Corvid::ExtractionCandidate.unscoped.count
  end

  test "a repeated field in one extractor result is refused before any vault write" do
    ref = referral
    vault = CountingVault.new
    assert_raises(Corvid::DocumentExtractionReview::ExtractionRefused) do
      ingest(service([ field("invoice_number"), field("invoice_number", "SYNTHETIC_OTHER_398") ], vault: vault), ref)
    end
    assert_empty vault.texts
    assert_equal 0, Corvid::ExtractionCandidate.unscoped.count
  end

  test "ingesting a document a second time is refused and keeps the first candidates" do
    ref = referral
    ingest(service, ref)
    assert_raises(Corvid::DocumentExtractionReview::ExtractionRefused) { ingest(service, ref) }
    assert_equal 1, Corvid::ExtractionCandidate.unscoped.count
  end

  test "a nil referral raises ArgumentError" do
    assert_raises(ArgumentError) do
      service.ingest(referral: nil, document_kind: "invoice", document_token: DOC)
    end
  end

  test "an unsaved facility change on the referral object is refused, not copied" do
    ref = referral
    ref.facility_identifier = OTHER_FACILITY
    assert_raises(Corvid::CrossTenantAccessError) { ingest(service, ref) }
    assert_equal 0, Corvid::ExtractionCandidate.unscoped.count
  end

  test "correct on a reviewed candidate raises AlreadyReviewed without vaulting the text" do
    ref = referral
    candidate = ingest(service, ref).first
    service.accept(candidate, reviewer: STAFF)
    vault = CountingVault.new
    assert_raises(Corvid::DocumentExtractionReview::AlreadyReviewed) do
      service(vault: vault).correct(candidate, reviewer: STAFF, value: "SYNTHETIC_LATE_398")
    end
    assert_empty vault.texts
  end

  test "a failing vault on correct raises without the corrected text and leaves the row pending" do
    ref = referral
    candidate = ingest(service, ref).first
    error = assert_raises(StandardError) do
      service(vault: CountingVault.new(raise_with: "vault down")).correct(
        candidate, reviewer: STAFF, value: "SYNTHETIC_CORRECTION_398"
      )
    end
    refute_includes error.message, "SYNTHETIC_CORRECTION_398"
    assert_nil error.cause
    assert_equal "pending", with_tenant(TENANT) { candidate.reload.status }
  end

  test "review and listing refuse a conflicting ambient tenant" do
    ref = referral
    candidate = ingest(service, ref).first
    with_tenant("tnt_398_sg_ambient") do
      assert_raises(Corvid::CrossTenantAccessError) { service.accept(candidate, reviewer: STAFF) }
      assert_raises(Corvid::CrossTenantAccessError) { service.candidates_for(ref) }
    end
    assert_equal "pending", with_tenant(TENANT) { candidate.reload.status }
  end

  test "review refuses an object that is not an ExtractionCandidate" do
    ref = referral
    candidate = ingest(service, ref).first
    impostor = Struct.new(:id).new(candidate.id)
    assert_raises(ArgumentError) { service.accept(impostor, reviewer: STAFF) }
    assert_raises(ArgumentError) { service.accept(ref, reviewer: STAFF) }
    assert_equal "pending", with_tenant(TENANT) { candidate.reload.status }
  end

  test "Field keeps the value out of pretty_inspect to_json and as_json" do
    f = field("invoice_number")
    refute_includes f.pretty_inspect, SECRET
    refute_includes f.to_json, SECRET
    refute_includes f.as_json.to_s, SECRET
    assert_equal SECRET, f.value
  end
end
