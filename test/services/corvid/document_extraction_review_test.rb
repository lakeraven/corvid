# frozen_string_literal: true

require "test_helper"
require_relative "../../support/fixed_document_extractor"

# corvid#398: ingest extractor output as pending candidates, then accept correct
# or reject in one shot. This slice never writes back to referrals or payments.
class Corvid::DocumentExtractionReviewTest < ActiveSupport::TestCase
  TENANT = "tnt_398"
  OTHER_TENANT = "tnt_398_other"
  FACILITY = "fac_398"
  OTHER_FACILITY = "fac_398_other"
  STAFF = "staff_398_1"
  DOC = "doc_398_a"
  EXTRACTOR_VERSION = "ext_398_v1"
  STORE_TOKEN = "tok_vault_398_a"
  SECRET_VALUE = "SYNTHETIC_EXTRACTED_ALPHA_398"
  AMBIENT_TENANT = "tnt_398_ambient"

  class RecordingVaultTextGateway
    attr_reader :calls

    def initialize(store_token: STORE_TOKEN, raise_on_store: nil, fail_after: nil)
      @calls = []
      @store_token = store_token
      @raise_on_store = raise_on_store
      @fail_after = fail_after
      @store_count = 0
    end

    def store(case_token:, kind:, text:)
      @calls << [ :store, case_token, kind, text ]
      @store_count += 1
      raise @raise_on_store if @raise_on_store
      if @fail_after && @store_count > @fail_after
        raise Corvid::VaultTextGateway::StoreError, "vault store failed after limit"
      end

      "#{@store_token}_#{@store_count}"
    end

    def fetch(_token)
      nil
    end

    def dereference(_token)
      nil
    end
  end

  class RaisingExtractor < FixedDocumentExtractor
    def extract(document_token:, document_kind:)
      super
      raise RuntimeError, "extractor exploded"
    end
  end

  setup do
    @vault = RecordingVaultTextGateway.new
    Corvid::TenantContext.reset!
  end

  teardown do
    Corvid::TenantContext.reset!
  end

  def build_referral(suffix = "a", tenant: TENANT, facility: FACILITY)
    with_tenant(tenant) do
      kase = Corvid::Case.create!(patient_identifier: "pt_398_#{suffix}", facility_identifier: facility)
      Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "rf_398_#{suffix}", facility_identifier: facility
      )
    end
  end

  def field(name, value = SECRET_VALUE, **rest)
    Corvid::DocumentExtractor::Field.new(
      { field: name, value: value, page: 1, span_start: 0, span_end: value.length,
        confidence: 0.9, extractor_version: EXTRACTOR_VERSION }.merge(rest)
    )
  end

  def service(tenant: TENANT, facility: nil, extractor: nil, vault: @vault)
    extractor ||= FixedDocumentExtractor.new([ field("authorization_number") ])
    Corvid::DocumentExtractionReview.new(tenant: tenant, facility: facility, extractor: extractor, vault: vault)
  end

  def financial_counts
    {
      prc_payment: Corvid::PrcPayment.count,
      payment: Corvid::Payment.count,
      claim: Corvid::ClaimSubmission.count,
      obligation: Corvid::PrcObligation.count,
      determination: Corvid::Determination.count
    }
  end

  def assert_financial_counts_unchanged(before)
    after = financial_counts
    before.each { |key, count| assert_equal count, after.fetch(key), "#{key} count changed" }
  end

  def referral_fingerprint(referral)
    with_tenant(referral.tenant_identifier) { referral.reload.attributes }
  end

  # -- extractor interface ---------------------------------------------------

  test "DocumentExtractor Base extract raises NotImplementedError" do
    assert_raises(NotImplementedError) do
      Corvid::DocumentExtractor::Base.new.extract(document_token: DOC, document_kind: "invoice")
    end
  end

  test "DocumentExtractor Field is a keyword-initialized value object" do
    f = field("invoice_number", "INV-398", page: 2, span_start: 1, span_end: 7, confidence: nil)
    assert_equal "invoice_number", f.field
    assert_equal "INV-398", f.value
    assert_equal 2, f.page
    assert_equal 1, f.span_start
    assert_equal 7, f.span_end
    assert_nil f.confidence
    assert_equal EXTRACTOR_VERSION, f.extractor_version
  end

  test "FixedDocumentExtractor returns configured fields and records calls" do
    fields = [ field("authorization_number", "AUTH-398") ]
    extractor = FixedDocumentExtractor.new(fields)
    result = extractor.extract(document_token: DOC, document_kind: "prc_authorization")
    assert_equal fields, result
    assert_equal [ { document_token: DOC, document_kind: "prc_authorization" } ], extractor.calls
  end

  # -- constructor -----------------------------------------------------------

  test "omitting tenant keyword raises ArgumentError" do
    assert_raises(ArgumentError) do
      Corvid::DocumentExtractionReview.new(extractor: FixedDocumentExtractor.new([]))
    end
  end

  test "blank tenant raises MissingTenantContextError and never uses ambient tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::DocumentExtractionReview.new(tenant: nil, extractor: FixedDocumentExtractor.new([]))
    end
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::DocumentExtractionReview.new(tenant: "  ", extractor: FixedDocumentExtractor.new([]))
    end
  end

  test "nil extractor raises ArgumentError" do
    assert_raises(ArgumentError) do
      Corvid::DocumentExtractionReview.new(tenant: TENANT, extractor: nil)
    end
  end

  # -- ingest guards ---------------------------------------------------------

  test "ingest refuses a referral from another tenant" do
    referral = build_referral("xt", tenant: OTHER_TENANT, facility: OTHER_FACILITY)
    assert_raises(Corvid::CrossTenantAccessError) do
      service(tenant: TENANT).ingest(referral: referral, document_kind: "prc_authorization", document_token: DOC)
    end
    assert_equal 0, Corvid::ExtractionCandidate.count
  end

  test "ingest refuses a referral from another facility when the service is facility scoped" do
    referral = build_referral("fac", facility: OTHER_FACILITY)
    assert_raises(Corvid::CrossTenantAccessError) do
      service(facility: FACILITY).ingest(referral: referral, document_kind: "prc_authorization", document_token: DOC)
    end
  end

  test "ingest refuses when ambient tenant conflicts with the service tenant" do
    referral = build_referral
    Corvid::TenantContext.with_tenant(AMBIENT_TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) do
        service.ingest(referral: referral, document_kind: "prc_authorization", document_token: DOC)
      end
    end
    assert_equal 0, Corvid::ExtractionCandidate.count
  end

  # -- ingest success --------------------------------------------------------

  test "ingest stores each value in the vault before creating pending candidates in one transaction" do
    referral = build_referral
    fields = [
      field("authorization_number", "AUTH-ONE"),
      field("authorized_amount", "100.00")
    ]
    extractor = FixedDocumentExtractor.new(fields)
    svc = service(extractor: extractor)

    with_tenant(TENANT) do
      before = financial_counts
      fingerprint = referral_fingerprint(referral)

      candidates = svc.ingest(referral: referral, document_kind: "prc_authorization", document_token: DOC)

      assert_equal 2, candidates.size
      assert candidates.all? { |c| c.status == "pending" && c.persisted? }
      assert_equal 2, Corvid::ExtractionCandidate.count
      assert_equal 2, @vault.calls.size
      stored_texts = @vault.calls.map { |(_op, _case_token, _kind, text)| text }
      stored_texts.each do |text|
        Corvid::ExtractionCandidate.find_each do |row|
          row.attributes.values.each { |v| refute_equal text, v if v.is_a?(String) }
        end
      end
      @vault.calls.each do |_op, case_token, kind, _text|
        assert_equal referral.case.id.to_s, case_token
        assert_equal :extraction_value, kind
      end
      assert_equal fingerprint, referral_fingerprint(referral)
      assert_financial_counts_unchanged(before)
      assert_equal 1, extractor.calls.size
    end
  end

  test "ingest with an empty extractor result creates no candidates" do
    referral = build_referral
    with_tenant(TENANT) do
      result = service(extractor: FixedDocumentExtractor.new([])).ingest(
        referral: referral, document_kind: "invoice", document_token: DOC
      )
      assert_equal [], result
      assert_equal 0, Corvid::ExtractionCandidate.count
      assert_empty @vault.calls
    end
  end

  # -- ingest refused (all-or-nothing) ---------------------------------------

  test "ingest raises ExtractionRefused when the extractor raises and leaves zero rows" do
    referral = build_referral
    with_tenant(TENANT) do
      error = assert_raises(Corvid::DocumentExtractionReview::ExtractionRefused) do
        service(extractor: RaisingExtractor.new([ field("authorization_number") ])).ingest(
          referral: referral, document_kind: "prc_authorization", document_token: DOC
        )
      end
      refute_includes error.message, SECRET_VALUE
      assert_equal 0, Corvid::ExtractionCandidate.count
    end
  end

  test "ingest raises ExtractionRefused for non-array extractor output" do
    referral = build_referral
    bad = Class.new(Corvid::DocumentExtractor::Base) do
      def extract(document_token:, document_kind:)
        { field: "authorization_number" }
      end
    end
    with_tenant(TENANT) do
      assert_raises(Corvid::DocumentExtractionReview::ExtractionRefused) do
        service(extractor: bad.new).ingest(referral: referral, document_kind: "prc_authorization", document_token: DOC)
      end
      assert_equal 0, Corvid::ExtractionCandidate.count
    end
  end

  test "ingest raises ExtractionRefused when an element is not a Field" do
    referral = build_referral
    bad = FixedDocumentExtractor.new([ { field: "authorization_number", value: SECRET_VALUE } ])
    with_tenant(TENANT) do
      error = assert_raises(Corvid::DocumentExtractionReview::ExtractionRefused) do
        service(extractor: bad).ingest(referral: referral, document_kind: "prc_authorization", document_token: DOC)
      end
      refute_includes error.message, SECRET_VALUE
      assert_equal 0, Corvid::ExtractionCandidate.count
    end
  end

  test "ingest raises ExtractionRefused for a disallowed field blank value or non-string value" do
    referral = build_referral
    cases = [
      FixedDocumentExtractor.new([ field("billed_amount") ]),
      FixedDocumentExtractor.new([ field("authorization_number", "") ]),
      FixedDocumentExtractor.new([ field("authorization_number", 123) ])
    ]
    with_tenant(TENANT) do
      cases.each do |extractor|
        error = assert_raises(Corvid::DocumentExtractionReview::ExtractionRefused) do
          service(extractor: extractor).ingest(
            referral: referral, document_kind: "prc_authorization", document_token: DOC
          )
        end
        refute_includes error.message, SECRET_VALUE
        assert_equal 0, Corvid::ExtractionCandidate.count
        @vault.calls.clear
      end
    end
  end

  test "ingest raises ExtractionRefused when vault store fails and rolls back all candidates" do
    referral = build_referral
    vault = RecordingVaultTextGateway.new(fail_after: 1)
    fields = [ field("authorization_number", "A"), field("authorized_amount", "B") ]
    with_tenant(TENANT) do
      error = assert_raises(Corvid::DocumentExtractionReview::ExtractionRefused) do
        service(extractor: FixedDocumentExtractor.new(fields), vault: vault).ingest(
          referral: referral, document_kind: "prc_authorization", document_token: DOC
        )
      end
      refute_includes error.message, "A"
      refute_includes error.message, "B"
      assert_equal 0, Corvid::ExtractionCandidate.count
    end
  end

  # -- accept correct reject -------------------------------------------------

  def ingest_one(referral, extractor: nil)
    with_tenant(TENANT) do
      service(extractor: extractor).ingest(
        referral: referral, document_kind: "prc_authorization", document_token: DOC
      ).first
    end
  end

  test "accept marks a pending candidate accepted with reviewer and timestamp" do
    referral = build_referral
    candidate = ingest_one(referral)
    svc = service

    travel_to(Time.utc(2026, 6, 2, 9, 0, 0)) do
      with_tenant(TENANT) do
        fingerprint = referral_fingerprint(referral)
        before = financial_counts
        svc.accept(candidate, reviewer: STAFF)
        candidate.reload
        assert_equal "accepted", candidate.status
        assert_equal STAFF, candidate.reviewed_by_identifier
        assert_equal Time.current, candidate.reviewed_at
        assert_nil candidate.corrected_value_token
        assert_equal fingerprint, referral_fingerprint(referral)
        assert_financial_counts_unchanged(before)
      end
    end
  end

  test "correct stores the new value in the vault before persisting corrected status" do
    referral = build_referral
    candidate = ingest_one(referral)
    vault = RecordingVaultTextGateway.new
    svc = service(vault: vault)
    corrected_text = "SYNTHETIC_CORRECTED_398"

    with_tenant(TENANT) do
      svc.correct(candidate, reviewer: STAFF, value: corrected_text)
      store_call = vault.calls.find { |c| c[2] == :extraction_value && c[3] == corrected_text }
      refute_nil store_call
      candidate.reload
      assert_equal "corrected", candidate.status
      assert_equal "#{STORE_TOKEN}_1", candidate.corrected_value_token
    end
  end

  test "reject records a listed rejection reason and leaves value_token untouched" do
    referral = build_referral
    candidate = ingest_one(referral)
    original = candidate.value_token

    with_tenant(TENANT) do
      service.reject(candidate, reviewer: STAFF, reason: "wrong_value")
      candidate.reload
      assert_equal "rejected", candidate.status
      assert_equal "wrong_value", candidate.rejection_reason
      assert_equal original, candidate.value_token
    end
  end

  test "review actions refuse blank reviewer unknown rejection reason and non-pending rows" do
    referral = build_referral
    pending = ingest_one(referral)

    svc = service
    assert_raises(ArgumentError) { svc.accept(pending, reviewer: "") }

    with_tenant(TENANT) do
      refute svc.reject(pending, reviewer: STAFF, reason: "bogus")
      assert_equal "pending", pending.reload.status
    end

    with_tenant(TENANT) { svc.accept(pending, reviewer: STAFF) }
    assert_raises(Corvid::DocumentExtractionReview::AlreadyReviewed) do
      svc.accept(pending, reviewer: STAFF)
    end
  end

  test "review refuses a candidate from another tenant or facility" do
    home = build_referral("home")
    candidate = ingest_one(home)
    other_referral = build_referral("other", tenant: OTHER_TENANT, facility: OTHER_FACILITY)

    assert_raises(Corvid::CrossTenantAccessError) do
      service(tenant: OTHER_TENANT).accept(candidate, reviewer: STAFF)
    end

    away = build_referral("away", facility: OTHER_FACILITY)
    away_candidate = ingest_one(away)
    assert_raises(Corvid::CrossTenantAccessError) do
      service(facility: FACILITY).reject(away_candidate, reviewer: STAFF, reason: "wrong_value")
    end

    refute_nil other_referral
  end

  # -- queries ----------------------------------------------------------------

  test "candidates_for returns tenant-scoped rows for the referral" do
    referral = build_referral
    ingest_one(referral)
    with_tenant(TENANT) do
      rows = service.candidates_for(referral)
      assert_equal 1, rows.size
      assert_equal referral.id, rows.first.prc_referral_id
    end
    with_tenant(OTHER_TENANT) { assert_empty service(tenant: OTHER_TENANT).candidates_for(referral) }
  end

  test "accepted_for_write_back returns only accepted and corrected candidates" do
    referral = build_referral
    fields = [
      field("authorization_number", "A1"),
      field("authorized_amount", "A2"),
      field("vendor_identifier", "A3")
    ]
    created = with_tenant(TENANT) do
      service(extractor: FixedDocumentExtractor.new(fields)).ingest(
        referral: referral, document_kind: "prc_authorization", document_token: DOC
      )
    end
    svc = service
    with_tenant(TENANT) do
      svc.accept(created[0], reviewer: STAFF)
      svc.correct(created[1], reviewer: STAFF, value: "CORRECTED")
      svc.reject(created[2], reviewer: STAFF, reason: "illegible")
      write_back = svc.accepted_for_write_back(referral)
      assert_equal 2, write_back.size
      assert_equal %w[accepted corrected].sort, write_back.map(&:status).sort
    end
  end

  test "ingest accept correct and reject never change referral attributes or updated_at" do
    referral = build_referral
    with_tenant(TENANT) do
      snapshot = referral_fingerprint(referral)
      updated_at = referral.reload.updated_at

      svc = service(extractor: FixedDocumentExtractor.new([
        field("authorization_number", "N1"),
        field("authorized_amount", "N2"),
        field("vendor_identifier", "N3")
      ]))
      rows = svc.ingest(referral: referral, document_kind: "prc_authorization", document_token: DOC)
      assert_equal snapshot, referral_fingerprint(referral)
      assert_equal updated_at, referral.reload.updated_at

      svc.accept(rows[0], reviewer: STAFF)
      assert_equal snapshot, referral_fingerprint(referral)
      assert_equal updated_at, referral.reload.updated_at

      svc.correct(rows[1], reviewer: STAFF, value: "NEW")
      assert_equal snapshot, referral_fingerprint(referral)
      assert_equal updated_at, referral.reload.updated_at

      svc.reject(rows[2], reviewer: STAFF, reason: "wrong_value")
      assert_equal snapshot, referral_fingerprint(referral)
      assert_equal updated_at, referral.reload.updated_at
    end
  end
end
