# frozen_string_literal: true

require "test_helper"

class Corvid::DenialWorkItemOpeningTest < ActiveSupport::TestCase
  TENANT = "tnt_example"
  OTHER_TENANT = "tnt_other"
  PAYMENT_DATE = Date.new(2001, 3, 17)

  class HistoryAdapter < Struct.new(:history, keyword_init: true)
    def fetch_remittances(date_range: nil)
      history
    end
  end

  test "hash-form codes with amounts open the queue the classifier names" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-HASH")
      process_lines(claim, [
        { paid_amount: 0, status: "denied",
          adjustment_codes: [ { group_code: "CO", reason_code: "197", amount: "400.00" } ] }
      ], remittance_identifier: "REM-DWI-HASH")

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "authorization", item.work_queue
      assert_equal "denied", item.outcome
      assert_equal %w[CO-197], item.adjustment_codes
      assert_equal 40_000, item.adjustment_amount_cents
    end
  end

  test "denial explained by denied_amount with codes without amounts routes by those codes" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-DENIEDAMT")
      process_lines(claim, [
        { paid_amount: 0, status: "denied", denied_amount: 400.0,
          adjustment_codes: [ "CO-197" ] }
      ], remittance_identifier: "REM-DWI-DENIEDAMT")

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "authorization", item.work_queue
      assert_equal "denied", item.outcome
      assert_equal %w[CO-197], item.adjustment_codes
      assert_equal 40_000, item.adjustment_amount_cents
    end
  end

  test "string-keyed hash codes do not store free text" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-STRKEYS")
      note = "see note for member"
      process_lines(claim, [
        { paid_amount: 0, status: "denied",
          adjustment_codes: [ { "code" => note, "amount" => "400.00" } ],
          denial_reason: "MOCK PAYER NARRATIVE 002" }
      ], remittance_identifier: "REM-DWI-STRKEYS")

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
      refute_includes item.adjustment_codes, note
      refute item.attributes.values.any? { |value| value.to_s.include?(note) }
      refute item.attributes.values.any? { |value| value.to_s.include?("MOCK PAYER NARRATIVE") }
    end
  end

  test "paid line with invalid UTF-8 adjustment codes processes and marks the claim paid" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-BADUTF")
      assert_nothing_raised do
        process_lines(claim, [
          { paid_amount: 400.0, status: "paid",
            adjustment_codes: [ "\xFF\xFE".dup.force_encoding("UTF-8"),
                                "CO-45:\xFF".dup.force_encoding("UTF-8") ] }
        ], remittance_identifier: "REM-DWI-BADUTF")
      end

      assert_equal "paid", claim.reload.status
    end
  end

  test "an item whose claim belongs to another tenant is refused" do
    foreign_claim = with_tenant(OTHER_TENANT) { create_claim("CLM-DWI-XTENANT") }

    with_tenant(TENANT) do
      item = Corvid::DenialWorkItem.new(
        claim_submission: foreign_claim,
        tenant_identifier: TENANT,
        work_queue: "authorization",
        outcome: "denied",
        status: "open",
        adjustment_codes: %w[CO-197],
        billed_amount_cents: 40_000,
        paid_amount_cents: 0,
        adjustment_amount_cents: 40_000,
        patient_responsibility_cents: 0,
        currency_iso: "USD",
        remittance_digest: "dig-xtenant"
      )

      refute item.valid?
      assert_includes item.errors[:claim_submission], "must belong to the same tenant"
    end
  end

  private

  def process_lines(claim, lines, remittance_identifier:)
    remittance = {
      remittance_identifier: remittance_identifier,
      payer_name: "Test Payer",
      payment_date: PAYMENT_DATE,
      total_paid: 0,
      line_items: lines.map { |line| line.merge(claim_identifier: claim.claim_identifier) }
    }
    Corvid::RemittanceProcessor.call([ remittance ], adapter: HistoryAdapter.new(history: []))
  end

  def create_claim(claim_identifier, billed: 400.0)
    Corvid::ClaimSubmission.create!(
      patient_identifier: "pt_example_1",
      claim_type: "professional",
      claim_identifier: claim_identifier,
      service_date: Date.new(2001, 3, 17),
      status: "accepted",
      submitted_at: 2.days.ago,
      billed_amount: billed
    )
  end
end
