# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"
require_relative "../../support/extraction_candidate_helpers"

# corvid#398: extracted PDF fields are pending candidates until a human accepts,
# corrects or rejects them. This file covers creation: a row is created pending
# with no review metadata, the code lists and token rules hold in the model and
# the database, and no instance write changes or removes a row. Only tokens are
# stored in corvid tables (ADR 0003).
class Corvid::ExtractionCandidateTest < ActiveSupport::TestCase
  include DbConstraintHelpers
  include ExtractionCandidateHelpers

  TENANT = "tnt_398"
  OTHER_TENANT = "tnt_398_other"
  FACILITY = "fac_398"
  OTHER_FACILITY = "fac_398_other"
  STAFF = "staff_398_1"
  DOC = "doc_398_a"
  CORRECTED_TOKEN = "tok_corr_398_a"
  T_REVIEW = Time.utc(2026, 6, 1, 12, 0, 0)

  setup { Corvid::TenantContext.reset! }
  teardown { Corvid::TenantContext.reset! }

  def build_referral(suffix = "a", facility: FACILITY)
    extraction_referral(suffix, facility: facility)
  end

  def build_candidate(referral, **attrs)
    extraction_candidate(referral, **attrs)
  end

  def persist_pending(referral, **attrs)
    candidate = build_candidate(referral, **attrs)
    assert candidate.save, candidate.errors.full_messages.inspect
    candidate
  end

  def raw_row(referral, overrides = {})
    extraction_candidate_row(referral, tenant: TENANT, **overrides)
  end

  # An invoice candidate on a referral of its own, for the write-guard tests.
  def guard_candidate(**attrs)
    @guard_referral ||= build_referral("guard", facility: "fac_398_guard")
    create_extraction_candidate!(
      @guard_referral, facility_identifier: "fac_398_guard", document_kind: "invoice",
      document_token: "doc_398_guard", field: "invoice_number", value_token: "tok_398_guard", **attrs
    )
  end

  def reviewed_attrs(status)
    {
      status: status,
      reviewed_by_identifier: STAFF,
      reviewed_at: T_REVIEW,
      corrected_value_token: (status == "corrected" ? CORRECTED_TOKEN : nil),
      rejection_reason: (status == "rejected" ? "wrong_value" : nil)
    }
  end

  def assert_no_row_created
    before = Corvid::ExtractionCandidate.unscoped.count
    yield
    assert_equal before, Corvid::ExtractionCandidate.unscoped.count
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

  # -- document kind, field, token and metadata rules -------------------------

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

  test "document_token and value_token with spaces are refused as free text" do
    with_tenant(TENANT) do
      referral = build_referral
      %i[document_token value_token].each do |attr|
        candidate = build_candidate(referral, attr => "SYNTHETIC INVOICE LINE 398")
        refute candidate.save, "#{attr} with spaces should be refused"
        assert candidate.errors[attr].any?
      end
    end
  end

  test "an extractor_version that is not a short plain code is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      [ "v" * 65, "ext 398 has spaces", { "note" => "SYNTHETIC_TEXT_398" } ].each do |version|
        candidate = build_candidate(referral, extractor_version: version)
        refute candidate.save, "extractor_version #{version.inspect} should be refused"
        assert candidate.errors[:extractor_version].any?
      end
    end
  end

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
      refute build_candidate(referral, span_start: -1, span_end: 5).valid?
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

  test "page and span values beyond the integer column range are validation errors" do
    with_tenant(TENANT) do
      referral = build_referral
      big = 2**40
      [ { source_page: big }, { span_start: 0, span_end: big } ].each do |attrs|
        candidate = Corvid::ExtractionCandidate.new(
          { prc_referral: referral, facility_identifier: FACILITY, document_kind: "invoice",
            document_token: "doc_398_guard_big", field: "invoice_number", value_token: "tok_398_big",
            extractor_version: "ext_398_v1", status: "pending" }.merge(attrs)
        )
        refute candidate.valid?, attrs.inspect
      end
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

  test "save bang with validate false on an accepted create raises RecordNotSaved and leaves no row" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, **reviewed_attrs("accepted"))
      assert_no_row_created do
        assert_raises(ActiveRecord::RecordNotSaved) { candidate.save!(validate: false) }
      end
    end
  end

  test "save bang with validate false on a corrected create raises RecordNotSaved and leaves no row" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, **reviewed_attrs("corrected"))
      assert_no_row_created do
        assert_raises(ActiveRecord::RecordNotSaved) { candidate.save!(validate: false) }
      end
    end
  end

  test "save bang with validate false on a rejected create raises RecordNotSaved and leaves no row" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, **reviewed_attrs("rejected"))
      assert_no_row_created do
        assert_raises(ActiveRecord::RecordNotSaved) { candidate.save!(validate: false) }
      end
    end
  end

  test "save with validate false on reviewed creates returns false and leaves no row" do
    with_tenant(TENANT) do
      referral = build_referral
      %w[accepted corrected rejected].each do |status|
        candidate = build_candidate(referral, **reviewed_attrs(status))
        before = Corvid::ExtractionCandidate.unscoped.count
        refute candidate.save(validate: false), "status #{status} should not insert"
        assert_equal before, Corvid::ExtractionCandidate.unscoped.count
      end
    end
  end

  test "save bang with validate false on pending carrying review metadata raises RecordNotSaved and leaves no row" do
    with_tenant(TENANT) do
      referral = build_referral
      [
        { reviewed_by_identifier: STAFF },
        { reviewed_at: T_REVIEW },
        { corrected_value_token: CORRECTED_TOKEN },
        { rejection_reason: "wrong_value" }
      ].each do |extra|
        candidate = build_candidate(referral, **extra)
        assert_no_row_created do
          assert_raises(ActiveRecord::RecordNotSaved) { candidate.save!(validate: false) }
        end
      end
    end
  end

  test "save with validate false on pending carrying review metadata returns false and leaves no row" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral, reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW)
      before = Corvid::ExtractionCandidate.unscoped.count
      refute candidate.save(validate: false)
      assert_equal before, Corvid::ExtractionCandidate.unscoped.count
    end
  end

  test "save with validate false on a plain pending candidate inserts the row" do
    with_tenant(TENANT) do
      candidate = build_candidate(build_referral)
      assert candidate.save(validate: false), candidate.errors.full_messages.inspect
      assert Corvid::ExtractionCandidate.unscoped.exists?(candidate.id)
      assert_equal "pending", candidate.reload.status
    end
  end

  test "save with validate false refuses spaced tokens, a free-text extractor version and a cross-tenant referral" do
    other = extraction_referral("xt", facility: OTHER_FACILITY, tenant: OTHER_TENANT)
    with_tenant(TENANT) do
      referral = build_referral
      [
        build_candidate(referral, value_token: "SYNTHETIC FREE TEXT 398"),
        build_candidate(referral, document_token: "SYNTHETIC PDF LINE 398"),
        build_candidate(referral, extractor_version: "a synthetic sentence 398"),
        build_candidate(other, field: "service_from_on"),
        build_candidate(referral, prc_referral: nil, prc_referral_id: other.id, field: "service_to_on")
      ].each do |candidate|
        assert_no_row_created { refute candidate.save(validate: false) }
      end
    end
  end

  # -- no instance write changes or removes a row -----------------------------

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

  test "update_columns update_column and delete on a candidate are refused" do
    with_tenant(TENANT) do
      candidate = guard_candidate
      assert_raises(ActiveRecord::ReadOnlyRecord) { candidate.update_columns(value_token: "tok_398_forged") }
      assert_raises(ActiveRecord::ReadOnlyRecord) { candidate.update_column(:status, "accepted") }
      assert_raises(ActiveRecord::ReadOnlyRecord) { candidate.delete }
      row = Corvid::ExtractionCandidate.find(candidate.id)
      assert_equal "tok_398_guard", row.value_token
      assert_equal "pending", row.status
    end
  end

  test "a second candidate for the same field of the same document is refused by the database" do
    with_tenant(TENANT) do
      guard_candidate
      assert_raises(ActiveRecord::RecordNotUnique) do
        ActiveRecord::Base.transaction(requires_new: true) { guard_candidate(value_token: "tok_398_dup") }
      end
      assert_equal 1, Corvid::ExtractionCandidate.count
    end
  end

  test "touch increment and decrement on a pending candidate are refused" do
    with_tenant(TENANT) do
      candidate = guard_candidate(source_page: 1)
      updated_at = Corvid::ExtractionCandidate.find(candidate.id).updated_at
      assert_raises(ActiveRecord::ReadOnlyRecord) { candidate.touch(time: Time.utc(2030, 1, 1)) }
      assert_raises(ActiveRecord::ReadOnlyRecord) { candidate.increment!(:source_page, 5) }
      assert_raises(ActiveRecord::ReadOnlyRecord) { candidate.decrement!(:source_page) }
      row = Corvid::ExtractionCandidate.find(candidate.id)
      assert_equal updated_at, row.updated_at
      assert_equal 1, row.source_page
      assert_equal "pending", row.status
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

  test "every check constraint on the table exists by name" do
    %w[document_kind field_kind status rejection_reason confidence source_page span document_token
       value_token extractor_version reviewer corrected_token review].each do |name|
      assert check_constraint_exists?("corvid_extraction_candidates", "corvid_extraction_cand_#{name}_check"),
             "missing corvid_extraction_cand_#{name}_check"
    end
  end

  test "the database rejects a field not allowed for the document kind" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects do
        Corvid::ExtractionCandidate.insert_all([ raw_row(referral, document_kind: "prc_authorization", field: "billed_amount") ])
      end
      assert_db_rejects do
        Corvid::ExtractionCandidate.insert_all([ raw_row(referral, document_kind: "invoice", field: "authorized_amount") ])
      end
    end
  end

  test "the database rejects blank document value and extractor tokens" do
    with_tenant(TENANT) do
      referral = build_referral
      %i[document_token value_token extractor_version].each do |column|
        assert_db_rejects { Corvid::ExtractionCandidate.insert_all([ raw_row(referral, column => "   ") ]) }
      end
    end
  end

  test "the database rejects a blank reviewer or a blank corrected token" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_db_rejects do
        Corvid::ExtractionCandidate.insert_all(
          [ raw_row(referral, status: "accepted", reviewed_by_identifier: "   ", reviewed_at: T_REVIEW) ]
        )
      end
      assert_db_rejects do
        Corvid::ExtractionCandidate.insert_all(
          [ raw_row(referral, status: "corrected", reviewed_by_identifier: STAFF, reviewed_at: T_REVIEW,
                    corrected_value_token: "   ") ]
        )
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
