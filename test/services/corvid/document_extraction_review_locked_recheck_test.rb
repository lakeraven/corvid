# frozen_string_literal: true

require "test_helper"
require_relative "../../support/fixed_document_extractor"

# corvid#398: the checks made under a row lock after the vault call. The
# extractor changes nothing, so the unlocked pre-vault check passes; the
# competing change happens inside the vault store, so only the locked
# recheck can refuse.
class Corvid::DocumentExtractionReviewLockedRecheckTest < ActiveSupport::TestCase
  TENANT = "tnt_398_lk"
  OTHER_TENANT = "tnt_398_lk_other"
  FACILITY = "fac_398_lk"
  OTHER_FACILITY = "fac_398_lk_other"
  STAFF = "staff_398_lk"
  OTHER_STAFF = "staff_398_lk_other"
  DOC = "doc_398_lk"
  SECRET = "SYNTHETIC_LK_VALUE_398"
  CORRECTION = "SYNTHETIC_LK_CORRECTION_398"

  setup { Corvid::TenantContext.reset! }
  teardown { Corvid::TenantContext.reset! }

  # Records each store and returns a token code, never the text.
  class PlainVault
    attr_reader :stores

    def initialize(prefix = "tok_398_lk_")
      @prefix = prefix
      @stores = []
    end

    def store(case_token:, kind:, text:)
      @stores << { case_token: case_token, kind: kind }
      "#{@prefix}#{@stores.size}"
    end
  end

  # Runs the competing change during the store, then returns a valid token.
  class RacingVault < PlainVault
    def initialize(prefix = "tok_398_lk_race_", &change)
      super(prefix)
      @change = change
    end

    def store(case_token:, kind:, text:)
      @change.call
      super
    end
  end

  def field(name = "invoice_number", value = SECRET)
    Corvid::DocumentExtractor::Field.new(
      field: name, value: value, page: 1, span_start: 0, span_end: 4, confidence: 0.5,
      extractor_version: "ext_398_lk_v1"
    )
  end

  def referral(suffix = "a", facility: FACILITY)
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_398_lk_#{suffix}", facility_identifier: facility)
      Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_398_lk_#{suffix}", facility_identifier: facility)
    end
  end

  def service(vault, facility: nil)
    Corvid::DocumentExtractionReview.new(
      tenant: TENANT, facility: facility, extractor: FixedDocumentExtractor.new([ field ]), vault: vault
    )
  end

  def change_referral(ref, **columns)
    Corvid::PrcReferral.unscoped.where(id: ref.id).update_all(columns)
  end

  def ingest_and_expect_locked_refusal(ref, vault, facility: nil)
    assert_raises(Corvid::CrossTenantAccessError) do
      service(vault, facility: facility).ingest(referral: ref, document_kind: "invoice", document_token: DOC)
    end
    assert_equal 0, Corvid::ExtractionCandidate.unscoped.count
    assert_equal 1, vault.stores.size
  end

  def pending_candidate(ref, facility: nil)
    candidate = service(PlainVault.new, facility: facility)
      .ingest(referral: ref, document_kind: "invoice", document_token: DOC).first
    assert_equal "pending", candidate.status
    candidate
  end

  def change_candidate(candidate, **columns)
    Corvid::ExtractionCandidate.unscoped.where(id: candidate.id).update_all(columns)
  end

  def stored_candidate(candidate)
    Corvid::ExtractionCandidate.unscoped.find_by(id: candidate.id)
  end

  # Ingest: the locked referral recheck inside the savepoint.

  test "locked recheck refuses ingest when referral facility changes during the vault store without service facility" do
    ref = referral
    vault = RacingVault.new { change_referral(ref, facility_identifier: OTHER_FACILITY) }
    ingest_and_expect_locked_refusal(ref, vault)
  end

  test "locked recheck refuses ingest when referral facility changes during the vault store with service facility" do
    ref = referral
    vault = RacingVault.new { change_referral(ref, facility_identifier: OTHER_FACILITY) }
    ingest_and_expect_locked_refusal(ref, vault, facility: FACILITY)
  end

  test "locked recheck refuses ingest when referral case changes during the vault store" do
    ref = referral
    other_case = with_tenant(TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_398_lk_other_case", facility_identifier: FACILITY)
    end
    vault = RacingVault.new { change_referral(ref, case_id: other_case.id) }
    ingest_and_expect_locked_refusal(ref, vault)
  end

  test "locked recheck refuses ingest when referral tenant changes during the vault store" do
    ref = referral
    vault = RacingVault.new { change_referral(ref, tenant_identifier: OTHER_TENANT) }
    ingest_and_expect_locked_refusal(ref, vault)
  end

  test "locked recheck refuses ingest when the referral row is deleted during the vault store" do
    ref = referral
    vault = RacingVault.new { Corvid::PrcReferral.unscoped.where(id: ref.id).delete_all }
    ingest_and_expect_locked_refusal(ref, vault)
    assert_not Corvid::PrcReferral.unscoped.exists?(id: ref.id)
  end

  test "control: a vault that changes nothing ingests one pending candidate" do
    ref = referral
    vault = RacingVault.new { nil }
    rows = service(vault).ingest(referral: ref, document_kind: "invoice", document_token: DOC)
    assert_equal 1, rows.size
    assert_equal 1, Corvid::ExtractionCandidate.unscoped.count
    assert_equal "pending", Corvid::ExtractionCandidate.unscoped.first.status
    assert_equal 1, vault.stores.size
  end

  # Correct: the locked status and visibility recheck in commit_review.

  test "locked recheck refuses a correction when another reviewer accepts during the vault store" do
    ref = referral
    candidate = pending_candidate(ref)
    original_token = candidate.value_token
    vault = RacingVault.new do
      change_candidate(candidate, status: "accepted", reviewed_by_identifier: OTHER_STAFF, reviewed_at: Time.current)
    end

    assert_raises(Corvid::DocumentExtractionReview::AlreadyReviewed) do
      service(vault).correct(candidate, reviewer: STAFF, value: CORRECTION)
    end

    assert_equal 1, vault.stores.size
    row = stored_candidate(candidate)
    assert_equal "accepted", row.status
    assert_equal OTHER_STAFF, row.reviewed_by_identifier
    assert_nil row.corrected_value_token
    assert_equal original_token, row.effective_value_token
    assert_not_equal "tok_398_lk_race_1", row.effective_value_token
  end

  test "locked recheck refuses a correction when another reviewer rejects during the vault store" do
    ref = referral
    candidate = pending_candidate(ref)
    reason = Corvid::ExtractionCandidate::REJECTION_REASONS.first
    vault = RacingVault.new do
      change_candidate(
        candidate, status: "rejected", rejection_reason: reason,
                   reviewed_by_identifier: OTHER_STAFF, reviewed_at: Time.current
      )
    end
    svc = service(vault)

    assert_raises(Corvid::DocumentExtractionReview::AlreadyReviewed) do
      svc.correct(candidate, reviewer: STAFF, value: CORRECTION)
    end

    assert_equal 1, vault.stores.size
    row = stored_candidate(candidate)
    assert_equal "rejected", row.status
    assert_equal reason, row.rejection_reason
    assert_equal OTHER_STAFF, row.reviewed_by_identifier
    assert_nil row.corrected_value_token
    assert_nil row.effective_value_token
    assert_empty svc.accepted_for_write_back(ref)
  end

  test "locked recheck refuses a correction when the candidate facility changes during the vault store" do
    ref = referral
    candidate = pending_candidate(ref, facility: FACILITY)
    vault = RacingVault.new { change_candidate(candidate, facility_identifier: OTHER_FACILITY) }

    assert_raises(Corvid::CrossTenantAccessError) do
      service(vault, facility: FACILITY).correct(candidate, reviewer: STAFF, value: CORRECTION)
    end

    assert_equal 1, vault.stores.size
    row = stored_candidate(candidate)
    assert_equal "pending", row.status
    assert_nil row.reviewed_by_identifier
    assert_nil row.corrected_value_token
    assert_nil row.effective_value_token
  end

  test "locked recheck refuses a correction when the candidate row is deleted during the vault store" do
    ref = referral
    candidate = pending_candidate(ref)
    vault = RacingVault.new { Corvid::ExtractionCandidate.unscoped.where(id: candidate.id).delete_all }

    assert_raises(Corvid::CrossTenantAccessError) do
      service(vault).correct(candidate, reviewer: STAFF, value: CORRECTION)
    end

    assert_equal 1, vault.stores.size
    assert_nil stored_candidate(candidate)
    assert_equal 0, Corvid::ExtractionCandidate.unscoped.count
  end
end
