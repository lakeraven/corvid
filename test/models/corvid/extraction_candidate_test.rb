# frozen_string_literal: true

require "test_helper"

# corvid#398: extracted PDF fields are pending candidates until a human accepts,
# corrects or rejects them. Unreviewed or rejected rows never imply a value for
# write-back; only tokens are stored in corvid tables (ADR 0003).
class Corvid::ExtractionCandidateTest < ActiveSupport::TestCase
  TENANT = "tnt_398"
  OTHER_TENANT = "tnt_398_other"
  FACILITY = "fac_398"
  OTHER_FACILITY = "fac_398_other"
  STAFF = "staff_398_1"
  DOC = "doc_398_a"
  VALUE_TOKEN = "tok_val_398_a"
  CORRECTED_TOKEN = "tok_corr_398_a"
  EXTRACTOR_VERSION = "ext_398_v1"
  T_REVIEW = Time.utc(2026, 6, 1, 12, 0, 0)

  def build_referral(suffix = "a", facility: FACILITY)
    kase = Corvid::Case.create!(patient_identifier: "pt_398_#{suffix}", facility_identifier: facility)
    Corvid::PrcReferral.create!(
      case: kase, referral_identifier: "rf_398_#{suffix}", facility_identifier: facility
    )
  end

  def build_candidate(referral, **attrs)
    Corvid::ExtractionCandidate.new(
      { prc_referral: referral, facility_identifier: FACILITY, document_kind: "prc_authorization",
        document_token: DOC, field: "authorization_number", value_token: VALUE_TOKEN,
        extractor_version: EXTRACTOR_VERSION, status: "pending" }.merge(attrs)
    )
  end

  def persist_pending(referral, **attrs)
    candidate = build_candidate(referral, **attrs)
    assert candidate.save, candidate.errors.full_messages.inspect
    candidate
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(referral, overrides = {})
    { tenant_identifier: TENANT, facility_identifier: FACILITY, prc_referral_id: referral.id,
      document_kind: "prc_authorization", document_token: DOC, field: "authorization_number",
      value_token: VALUE_TOKEN, extractor_version: EXTRACTOR_VERSION, status: "pending" }.merge(overrides)
  end

  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  # -- constants and schema ---------------------------------------------------

  test "document kinds and field lists match the issue pin" do
    assert_equal %w[prc_authorization invoice], Corvid::ExtractionCandidate::DOCUMENT_KINDS
    expected = {
      "prc_authorization" => %w[authorization_number service_from_on service_to_on authorized_amount vendor_identifier],
      "invoice" => %w[invoice_number authorization_number service_from_on service_to_on billed_amount vendor_identifier]
    }
    assert_equal expected, Corvid::ExtractionCandidate::FIELDS_BY_KIND
    assert Corvid::ExtractionCandidate::FIELDS_BY_KIND.frozen?
  end

  test "status and rejection reason codes match the issue pin" do
    assert_equal %w[pending accepted corrected rejected], Corvid::ExtractionCandidate::STATUSES
    assert_equal %w[wrong_value not_in_document illegible wrong_document], Corvid::ExtractionCandidate::REJECTION_REASONS
  end

  test "table is corvid_extraction_candidates with the pinned columns" do
    assert_equal "corvid_extraction_candidates", Corvid::ExtractionCandidate.table_name
    expected = %w[id tenant_identifier facility_identifier prc_referral_id document_kind document_token field
                  value_token source_page span_start span_end confidence extractor_version status
                  reviewed_by_identifier reviewed_at corrected_value_token rejection_reason created_at updated_at]
    assert_equal expected.sort, Corvid::ExtractionCandidate.column_names.sort
  end

  test "there is no free-text column, so no new PHI surface" do
    names = Corvid::ExtractionCandidate.column_names
    %w[note reason_text comment value_text text name].each do |word|
      assert names.none? { |n| n.include?(word) }, "column containing #{word.inspect} found in #{names.inspect}"
    end
  end

  test "required columns are NOT NULL and review metadata is nullable" do
    cols = Corvid::ExtractionCandidate.columns_hash
    %w[tenant_identifier prc_referral_id document_kind document_token field value_token extractor_version status].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    %w[facility_identifier source_page span_start span_end confidence reviewed_by_identifier reviewed_at
       corrected_value_token rejection_reason].each do |c|
      assert_equal true, cols.fetch(c).null, "#{c} should be nullable"
    end
  end

  # -- associations and tenant -----------------------------------------------

  test "a candidate requires a referral in the same tenant" do
    referral = nil
    with_tenant(OTHER_TENANT) { referral = build_referral("xt", facility: OTHER_FACILITY) }

    with_tenant(TENANT) do
      candidate = build_candidate(build_referral("home"), prc_referral: referral)
      refute candidate.valid?
      assert_match(/same tenant/, candidate.errors[:prc_referral].first)
    end
  end

  test "a candidate without a referral is invalid" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, prc_referral: nil)
      refute candidate.save
      assert candidate.errors[:prc_referral].any?
    end
  end

  # -- document kind and field allow-lists -----------------------------------

  test "an unknown document kind is refused" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, document_kind: "purchase_order")
      refute candidate.save
      assert candidate.errors[:document_kind].any?
    end
  end

  test "a field not allowed for the document kind is refused" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, document_kind: "prc_authorization", field: "billed_amount")
      refute candidate.save
      assert candidate.errors[:field].any?
    end
  end

  test "every pinned field for each kind is accepted on a pending row" do
    with_tenant(TENANT) do
      referral = build_referral
      Corvid::ExtractionCandidate::FIELDS_BY_KIND.each do |kind, fields|
        fields.each do |field|
          row = build_candidate(referral, document_kind: kind, field: field, document_token: "doc_398_#{kind}")
          assert row.valid?, "#{kind}/#{field}: #{row.errors.full_messages.inspect}"
        end
      end
    end
  end

  # -- token and version presence --------------------------------------------

  test "document_token value_token and extractor_version must be present" do
    with_tenant(TENANT) do
      referral = build_referral
      %i[document_token value_token extractor_version].each do |attr|
        candidate = build_candidate(referral, attr => nil)
        refute candidate.save, "#{attr} nil should be refused"
        assert candidate.errors[attr].any?
        candidate = build_candidate(referral, attr => "   ")
        refute candidate.save, "#{attr} blank should be refused"
        assert candidate.errors[attr].any?
      end
    end
  end

  # -- source page span and confidence ---------------------------------------

  test "source_page is nil or an integer at least one" do
    with_tenant(TENANT) do
      referral = build_referral
      assert build_candidate(referral, source_page: nil).valid?
      assert build_candidate(referral, source_page: 1).valid?
      refute build_candidate(referral, source_page: 0).valid?
      refute build_candidate(referral, source_page: -1).valid?
    end
  end

  test "span_start and span_end are both nil or both integers with start less than end" do
    with_tenant(TENANT) do
      referral = build_referral
      assert build_candidate(referral, span_start: nil, span_end: nil).valid?
      assert build_candidate(referral, span_start: 0, span_end: 5).valid?
      refute build_candidate(referral, span_start: 0, span_end: nil).valid?
      refute build_candidate(referral, span_start: nil, span_end: 1).valid?
      refute build_candidate(referral, span_start: 5, span_end: 5).valid?
      refute build_candidate(referral, span_start: 6, span_end: 1).valid?
    end
  end

  test "confidence is nil or a number between zero and one inclusive" do
    with_tenant(TENANT) do
      referral = build_referral
      assert build_candidate(referral, confidence: nil).valid?
      assert build_candidate(referral, confidence: 0.0).valid?
      assert build_candidate(referral, confidence: 1.0).valid?
      refute build_candidate(referral, confidence: -0.01).valid?
      refute build_candidate(referral, confidence: 1.01).valid?
    end
  end

  test "status must be one of the pinned codes" do
    with_tenant(TENANT) do
      refute build_candidate(build_referral, status: "draft").valid?
    end
  end

  # -- new rows must be pending ----------------------------------------------

  test "creating a candidate already accepted or corrected is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      %w[accepted corrected rejected].each do |status|
        candidate = build_candidate(
          referral, status: status, reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
          corrected_value_token: (status == "corrected" ? CORRECTED_TOKEN : nil),
          rejection_reason: (status == "rejected" ? "wrong_value" : nil)
        )
        refute candidate.save, "status #{status} on create should be refused"
      end
    end
  end

  # -- review-field consistency (pending) ------------------------------------

  test "pending requires all review fields to be nil" do
    with_tenant(TENANT) do
      referral = build_referral
      [
        { reviewed_by_identifier: STAFF },
        { reviewed_at: T_REVIEW },
        { corrected_value_token: CORRECTED_TOKEN },
        { rejection_reason: "wrong_value" }
      ].each do |extra|
        refute build_candidate(referral, **extra).valid?
      end
    end
  end

  # -- review transitions via update -----------------------------------------

  test "accept fills reviewer and reviewed_at without corrected token or rejection reason" do
    with_tenant(TENANT) do
      candidate = persist_pending(build_referral)
      assert candidate.update(status: "accepted", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW)
      candidate.reload
      assert_equal "accepted", candidate.status
      assert_equal STAFF, candidate.reviewed_by_identifier
      assert_equal T_REVIEW, candidate.reviewed_at
      assert_nil candidate.corrected_value_token
      assert_nil candidate.rejection_reason
    end
  end

  test "correct fills reviewer reviewed_at and corrected_value_token only" do
    with_tenant(TENANT) do
      candidate = persist_pending(build_referral)
      assert candidate.update(
        status: "corrected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
        corrected_value_token: CORRECTED_TOKEN
      )
      candidate.reload
      assert_equal CORRECTED_TOKEN, candidate.corrected_value_token
      assert_nil candidate.rejection_reason
    end
  end

  test "reject fills reviewer reviewed_at and a listed rejection reason only" do
    with_tenant(TENANT) do
      candidate = persist_pending(build_referral)
      assert candidate.update(
        status: "rejected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
        rejection_reason: "not_in_document"
      )
      candidate.reload
      assert_equal "not_in_document", candidate.rejection_reason
      assert_nil candidate.corrected_value_token
    end
  end

  test "accepted corrected and rejected each refuse missing reviewer or reviewed_at" do
    with_tenant(TENANT) do
      base = persist_pending(build_referral)
      [
        { status: "accepted", reviewed_by_identifier: nil, reviewed_at: T_REVIEW },
        { status: "accepted", reviewed_by_identifier: STAFF, reviewed_at: nil },
        { status: "corrected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW, corrected_value_token: nil },
        { status: "rejected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW, rejection_reason: nil },
        { status: "rejected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW, rejection_reason: "bogus" }
      ].each do |attrs|
        candidate = Corvid::ExtractionCandidate.find(base.id)
        refute candidate.update(attrs), attrs.inspect
        assert_equal "pending", candidate.reload.status
      end
    end
  end

  test "accept refuses a corrected token and correct refuses a rejection reason" do
    with_tenant(TENANT) do
      pending = persist_pending(build_referral)
      refute pending.update(
        status: "accepted", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
        corrected_value_token: CORRECTED_TOKEN
      )
      refute persist_pending(build_referral("b")).update(
        status: "corrected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
        corrected_value_token: CORRECTED_TOKEN, rejection_reason: "wrong_value"
      )
    end
  end

  # -- immutability ----------------------------------------------------------

  test "only a pending candidate may be updated and only for the single review" do
    with_tenant(TENANT) do
      candidate = persist_pending(build_referral)
      original_token = candidate.value_token

      travel_to(T_REVIEW) do
        assert candidate.update(status: "accepted", reviewed_by_identifier: STAFF, reviewed_at: Time.current)
      end
      assert_equal original_token, candidate.reload.value_token

      assert refused? { candidate.update(status: "rejected", rejection_reason: "wrong_value") }
      assert refused? { candidate.update!(field: "vendor_identifier") }
      candidate.field = "invoice_number"
      assert refused? { candidate.save }
    end
  end

  test "a recorded candidate cannot be destroyed" do
    with_tenant(TENANT) do
      candidate = persist_pending(build_referral)
      assert refused? { candidate.destroy }
      assert refused? { candidate.destroy! }
      assert Corvid::ExtractionCandidate.exists?(candidate.id)
    end
  end

  test "pending rows cannot edit value_token field or document metadata" do
    with_tenant(TENANT) do
      candidate = persist_pending(build_referral)
      assert refused? { candidate.update(value_token: "tok_other") }
      assert refused? { candidate.update(field: "vendor_identifier") }
      assert refused? { candidate.update(document_token: "doc_398_b") }
    end
  end

  # -- effective_value_token -------------------------------------------------

  test "effective_value_token returns value for accepted corrected token for corrected and nil otherwise" do
    with_tenant(TENANT) do
      referral = build_referral
      pending = persist_pending(referral, field: "authorization_number")
      assert_nil pending.effective_value_token

      accepted = persist_pending(referral, field: "service_from_on", value_token: "tok_from")
      accepted.update!(status: "accepted", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW)
      assert_equal "tok_from", accepted.effective_value_token

      corrected = persist_pending(referral, field: "service_to_on", value_token: "tok_orig")
      corrected.update!(
        status: "corrected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
        corrected_value_token: CORRECTED_TOKEN
      )
      assert_equal CORRECTED_TOKEN, corrected.effective_value_token
      assert_equal "tok_orig", corrected.value_token

      rejected = persist_pending(referral, field: "authorized_amount", value_token: "tok_amt")
      rejected.update!(
        status: "rejected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
        rejection_reason: "illegible"
      )
      assert_nil rejected.effective_value_token
    end
  end

  # -- scopes ----------------------------------------------------------------

  test "pending reviewed and accepted_for_write_back scopes partition statuses" do
    with_tenant(TENANT) do
      referral = build_referral
      p = persist_pending(referral, field: "authorization_number")
      a = persist_pending(referral, field: "service_from_on")
      a.update!(status: "accepted", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW)
      c = persist_pending(referral, field: "service_to_on")
      c.update!(
        status: "corrected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
        corrected_value_token: CORRECTED_TOKEN
      )
      r = persist_pending(referral, field: "authorized_amount")
      r.update!(
        status: "rejected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
        rejection_reason: "wrong_document"
      )

      assert_equal [ p.id ], Corvid::ExtractionCandidate.pending.pluck(:id)
      assert_equal [ a.id, c.id, r.id ].sort, Corvid::ExtractionCandidate.reviewed.pluck(:id).sort
      assert_equal [ a.id, c.id ].sort, Corvid::ExtractionCandidate.accepted_for_write_back.pluck(:id).sort
    end
  end

  # -- database constraints (bypass model validation) ------------------------

  test "the database rejects an unknown document kind" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ExtractionCandidate.insert_all([ raw_row(referral, document_kind: "ledger") ]) }
      assert_equal 0, Corvid::ExtractionCandidate.count
    end
  end

  test "the database rejects an unknown status" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ExtractionCandidate.insert_all([ raw_row(referral, status: "draft") ]) }
    end
  end

  test "the database rejects an unknown rejection reason" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects do
        Corvid::ExtractionCandidate.insert_all(
          [ raw_row(referral, status: "rejected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
                    rejection_reason: "nope") ]
        )
      end
    end
  end

  test "the database rejects confidence outside zero to one" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ExtractionCandidate.insert_all([ raw_row(referral, confidence: 1.5) ]) }
      assert_db_rejects { Corvid::ExtractionCandidate.insert_all([ raw_row(referral, confidence: -0.1) ]) }
    end
  end

  test "the database rejects source_page below one" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ExtractionCandidate.insert_all([ raw_row(referral, source_page: 0) ]) }
    end
  end

  test "the database rejects a broken span pair" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects { Corvid::ExtractionCandidate.insert_all([ raw_row(referral, span_start: 0, span_end: nil) ]) }
      assert_db_rejects { Corvid::ExtractionCandidate.insert_all([ raw_row(referral, span_start: 3, span_end: 3) ]) }
    end
  end

  test "the database rejects pending rows that carry review metadata" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects do
        Corvid::ExtractionCandidate.insert_all([ raw_row(referral, reviewed_by_identifier: STAFF) ])
      end
    end
  end

  test "the database rejects accepted rows missing reviewer consistency" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects do
        Corvid::ExtractionCandidate.insert_all(
          [ raw_row(referral, status: "accepted", reviewed_at: T_REVIEW, corrected_value_token: CORRECTED_TOKEN) ]
        )
      end
    end
  end

  test "the database rejects corrected without corrected_value_token and rejected without rejection_reason" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects do
        Corvid::ExtractionCandidate.insert_all(
          [ raw_row(referral, status: "corrected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW) ]
        )
      end
      assert_db_rejects do
        Corvid::ExtractionCandidate.insert_all(
          [ raw_row(referral, status: "rejected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW) ]
        )
      end
    end
  end

  test "the database rejects a missing tenant identifier" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects do
        Corvid::ExtractionCandidate.unscoped.insert_all([ raw_row(referral, tenant_identifier: nil) ])
      end
    end
  end

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      referral = build_referral
      Corvid::ExtractionCandidate.insert_all([ raw_row(referral) ])
      assert_equal 1, Corvid::ExtractionCandidate.count
    end
  end

  # -- tenant isolation ------------------------------------------------------

  test "another tenant's candidates are invisible to the default scope" do
    with_tenant(OTHER_TENANT) { persist_pending(build_referral("iso", facility: OTHER_FACILITY), document_token: DOC) }

    with_tenant(TENANT) do
      assert_equal 0, Corvid::ExtractionCandidate.count
    end
    with_tenant(OTHER_TENANT) { assert_equal 1, Corvid::ExtractionCandidate.count }
  end
end
