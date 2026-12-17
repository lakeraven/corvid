# frozen_string_literal: true

require "test_helper"

# corvid#398 gate round 1: the single-review rule reads the stored row, so a
# stale in-memory copy cannot overwrite a review; instance-level writes that
# skip callbacks are refused; one candidate per field per document; and
# integers outside the column range are validation errors.
class Corvid::ExtractionCandidateReviewGuardTest < ActiveSupport::TestCase
  TENANT = "tnt_398_guard"
  FACILITY = "fac_398_guard"
  STAFF = "staff_398_guard"

  def referral
    @referral ||= begin
      kase = Corvid::Case.create!(patient_identifier: "pt_398_guard", facility_identifier: FACILITY)
      Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_398_guard", facility_identifier: FACILITY)
    end
  end

  def pending(**attrs)
    Corvid::ExtractionCandidate.create!(
      { prc_referral: referral, facility_identifier: FACILITY, document_kind: "invoice",
        document_token: "doc_398_guard", field: "invoice_number", value_token: "tok_398_guard",
        extractor_version: "ext_398_v1", status: "pending" }.merge(attrs)
    )
  end

  def accept!(candidate, reviewer = STAFF)
    candidate.update!(status: "accepted", reviewed_by_identifier: reviewer, reviewed_at: Time.current)
  end

  test "a stale pending copy cannot overwrite a review recorded since it was loaded" do
    with_tenant(TENANT) do
      candidate = pending
      stale = Corvid::ExtractionCandidate.find(candidate.id)
      accept!(candidate)

      refute stale.update(status: "rejected", reviewed_by_identifier: "staff_398_other",
                          reviewed_at: Time.current, rejection_reason: "wrong_value")
      refute stale.update(status: "corrected", reviewed_by_identifier: "staff_398_other",
                          reviewed_at: Time.current, corrected_value_token: "tok_398_forged")
      row = Corvid::ExtractionCandidate.find(candidate.id)
      assert_equal "accepted", row.status
      assert_equal STAFF, row.reviewed_by_identifier
      assert_nil row.corrected_value_token
    end
  end

  test "update_columns update_column and delete on a candidate are refused" do
    with_tenant(TENANT) do
      candidate = pending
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
      pending
      assert_raises(ActiveRecord::RecordNotUnique) do
        ActiveRecord::Base.transaction(requires_new: true) { pending(value_token: "tok_398_dup") }
      end
      assert_equal 1, Corvid::ExtractionCandidate.count
    end
  end

  test "page and span values beyond the integer column range are validation errors" do
    with_tenant(TENANT) do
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
  test "touch increment and decrement on a candidate are refused" do
    with_tenant(TENANT) do
      candidate = pending(source_page: 1)
      accept!(candidate)
      reviewed_at = Corvid::ExtractionCandidate.find(candidate.id).reviewed_at
      assert_raises(ActiveRecord::ReadOnlyRecord) { candidate.touch(:reviewed_at, time: Time.utc(2030, 1, 1)) }
      assert_raises(ActiveRecord::ReadOnlyRecord) { candidate.increment!(:source_page, 5) }
      assert_raises(ActiveRecord::ReadOnlyRecord) { candidate.decrement!(:source_page) }
      row = Corvid::ExtractionCandidate.find(candidate.id)
      assert_equal reviewed_at, row.reviewed_at
      assert_equal 1, row.source_page
    end
  end

  test "effective_value_token answers only from saved state" do
    with_tenant(TENANT) do
      candidate = pending
      stale = Corvid::ExtractionCandidate.find(candidate.id)
      candidate.update!(status: "rejected", reviewed_by_identifier: STAFF, reviewed_at: Time.current,
                        rejection_reason: "wrong_value")
      refute stale.update(status: "accepted", reviewed_by_identifier: STAFF, reviewed_at: Time.current)
      assert_nil stale.effective_value_token

      unsaved = Corvid::ExtractionCandidate.new(status: "accepted", value_token: "tok_398_unsaved")
      assert_nil unsaved.effective_value_token
    end
  end
  test "effective_value_token reads the stored row, not cleared dirty state" do
    with_tenant(TENANT) do
      candidate = pending
      candidate.status = "accepted"
      candidate.changes_applied
      assert_nil candidate.effective_value_token
    end
  end

  test "a review through the model refuses a corrected token or reviewer with spaces" do
    with_tenant(TENANT) do
      candidate = pending
      refute candidate.update(status: "corrected", reviewed_by_identifier: STAFF, reviewed_at: Time.current,
                              corrected_value_token: "SYNTHETIC INVOICE LINE 398")
      fresh = pending(field: "billed_amount")
      refute fresh.update(status: "accepted", reviewed_by_identifier: "Synthetic Reviewer 398", reviewed_at: Time.current)
    end
  end
end
