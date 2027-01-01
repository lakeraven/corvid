# frozen_string_literal: true

require "test_helper"

class Corvid::RemittanceProcessorDenialItemsTest < ActiveSupport::TestCase
  TENANT = "tnt_example"
  OTHER_TENANT = "tnt_other"
  PAYMENT_DATE = Date.new(2001, 3, 17)

  class HistoryAdapter < Struct.new(:history, keyword_init: true)
    def fetch_remittances(date_range: nil)
      history
    end
  end

  class UnknownHistoryAdapter
    def fetch_remittances(date_range: nil)
      nil
    end
  end

  test "balanced denial with CO-197 opens one authorization queue item on the claim" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-197")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-197",
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197:$400.00" ]
      )

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "authorization", item.work_queue
      assert_equal "denied", item.outcome
      assert_equal "open", item.status
      assert_equal %w[CO-197], item.adjustment_codes
      assert_equal 40_000, item.billed_amount_cents
      assert_equal 0, item.paid_amount_cents
      assert_equal 40_000, item.adjustment_amount_cents
    end
  end

  test "unmapped CO-999 routes to human_review with needs_human_review outcome" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-999")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-999",
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-999:$400.00" ]
      )

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
      assert_equal "open", item.status
    end
  end

  test "the same remittance twice in one processor call creates one work item" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-DUPCALL")
      remittance = denial_remittance(
        remittance_identifier: "REM-DWI-DUPCALL",
        claim_identifier: claim.claim_identifier,
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197:$400.00" ]
      )

      call_processor([ remittance, remittance.deep_dup ], adapter: HistoryAdapter.new(history: []))

      assert_equal 1, Corvid::DenialWorkItem.where(claim_submission: claim).count
    end
  end

  test "a remittance without identifier is idempotent by its content" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-NOID")
      remittance = denial_remittance(
        remittance_identifier: "REM-IGNORED",
        claim_identifier: claim.claim_identifier,
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197:$400.00" ]
      ).except(:remittance_identifier)
      duplicate = remittance.deep_dup

      call_processor([ remittance, duplicate ], adapter: HistoryAdapter.new(history: []))

      assert_equal 1, Corvid::DenialWorkItem.where(claim_submission: claim).count
    end
  end

  test "processing the same remittance twice creates exactly one work item" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-IDEM")
      remittance = denial_remittance(
        remittance_identifier: "REM-DWI-IDEM",
        claim_identifier: claim.claim_identifier,
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197:$400.00" ]
      )

      call_processor([ remittance ], adapter: HistoryAdapter.new(history: []))
      call_processor([ remittance ], adapter: HistoryAdapter.new(history: []))

      assert_equal 1, Corvid::DenialWorkItem.where(claim_submission: claim).count
    end
  end

  test "two remittances denying the same claim create two work items" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-TWO")
      call_processor([
        denial_remittance(remittance_identifier: "REM-DWI-A", claim_identifier: claim.claim_identifier,
                          paid_amount: 0, status: "denied", adjustment_codes: [ "CO-197:$400.00" ]),
        denial_remittance(remittance_identifier: "REM-DWI-B", claim_identifier: claim.claim_identifier,
                          payment_date: Date.new(2001, 3, 18),
                          paid_amount: 0, status: "denied", adjustment_codes: [ "CO-197:$400.00" ])
      ], adapter: HistoryAdapter.new(history: []))

      assert_equal 2, Corvid::DenialWorkItem.where(claim_submission: claim).count
    end
  end

  test "paid in full and contractual-adjustment payments open no denial work items" do
    with_tenant(TENANT) do
      paid_full = create_claim("CLM-DWI-PIF")
      contractual = create_claim("CLM-DWI-CO45")

      call_processor([
        denial_remittance(remittance_identifier: "REM-PIF", claim_identifier: paid_full.claim_identifier,
                          paid_amount: 400.0),
        denial_remittance(remittance_identifier: "REM-CO45", claim_identifier: contractual.claim_identifier,
                          paid_amount: 300.0, adjustment_codes: [ "CO-45:$100.00" ])
      ], adapter: HistoryAdapter.new(history: []))

      assert_equal 0, Corvid::DenialWorkItem.count
    end
  end

  test "denial that does not balance billed amount routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-UNBAL")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-UNBAL",
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197" ]
      )

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "claim without billed_amount routes unmapped denial money to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-NOBILL", billed: nil)
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-NOBILL",
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197:$400.00" ]
      )

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "line without paid_amount cannot be determined and routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-NOPAID")
      remittance = {
        remittance_identifier: "REM-DWI-NOPAID",
        payer_name: "Test Payer",
        payment_date: PAYMENT_DATE,
        total_paid: 0,
        line_items: [
          { claim_identifier: claim.claim_identifier, status: "denied",
            adjustment_codes: [ "CO-197:$400.00" ] }
        ]
      }

      call_processor([ remittance ], adapter: HistoryAdapter.new(history: []))

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "free-text adjustment codes are not stored and route to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-FREETEXT")
      note = "see note for member"
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-FREETEXT",
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "#{note}:$400.00" ],
        denial_reason: "MOCK PAYER NARRATIVE 001"
      )

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
      refute_includes item.adjustment_codes, note
      refute item.attributes.values.any? { |value| value.to_s.include?(note) }
      refute item.attributes.values.any? { |value| value.to_s.include?("MOCK PAYER NARRATIVE") }
    end
  end

  test "denial for a claim in another tenant opens no work item" do
    with_tenant(OTHER_TENANT) { create_claim("CLM-DWI-FOREIGN") }

    with_tenant(TENANT) do
      call_processor([
        denial_remittance(remittance_identifier: "REM-DWI-FOREIGN", claim_identifier: "CLM-DWI-FOREIGN",
                          paid_amount: 0, status: "denied", adjustment_codes: [ "CO-197:$400.00" ])
      ], adapter: HistoryAdapter.new(history: []))

      assert_equal 0, Corvid::DenialWorkItem.count
    end
  end

  test "unknown remittance history writes no denial work items" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-UNKNOWN")
      call_processor([
        denial_remittance(remittance_identifier: "REM-DWI-UNKNOWN", claim_identifier: claim.claim_identifier,
                          paid_amount: 0, status: "denied", adjustment_codes: [ "CO-197:$400.00" ])
      ], adapter: UnknownHistoryAdapter.new)

      assert_equal 0, Corvid::DenialWorkItem.count
    end
  end

  test "invalid amount in the batch raises and creates no denial work items" do
    with_tenant(TENANT) do
      ok_claim = create_claim("CLM-DWI-OK")
      bad_claim = create_claim("CLM-DWI-BAD")

      error = assert_raises(ArgumentError) do
        call_processor([
          denial_remittance(remittance_identifier: "REM-DWI-OK", claim_identifier: ok_claim.claim_identifier,
                            paid_amount: 10.0),
          denial_remittance(remittance_identifier: "REM-DWI-BAD", claim_identifier: bad_claim.claim_identifier,
                            paid_amount: "n/a")
        ], adapter: HistoryAdapter.new(history: []))
      end

      assert_match(/CLM-DWI-BAD/, error.message)
      assert_equal 0, Corvid::DenialWorkItem.count
    end
  end

  test "multiple lines for one claim in one remittance open a single work item" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-MULTI")
      remittance = {
        remittance_identifier: "REM-DWI-MULTI",
        payer_name: "Test Payer",
        payment_date: PAYMENT_DATE,
        total_paid: 0,
        line_items: [
          { claim_identifier: claim.claim_identifier, paid_amount: 0, status: "denied",
            adjustment_codes: [ "CO-197:$200.00" ] },
          { claim_identifier: claim.claim_identifier, paid_amount: 0, status: "denied",
            adjustment_codes: [ "CO-197:$200.00" ] }
        ]
      }

      call_processor([ remittance ], adapter: HistoryAdapter.new(history: []))

      assert_equal 1, Corvid::DenialWorkItem.where(claim_submission: claim).count
    end
  end

  test "denial line whose codes sum to billed but adjustment_amount disagrees routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-CODEADJ")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-CODEADJ",
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197:$400.00" ],
        adjustment_amount: 100.0
      )

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "two claim lines in one remittance with coded and unexplained money route to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-MIXLINES")
      remittance = {
        remittance_identifier: "REM-DWI-MIXLINES",
        payer_name: "Test Payer",
        payment_date: PAYMENT_DATE,
        total_paid: 0,
        line_items: [
          { claim_identifier: claim.claim_identifier, paid_amount: 0, status: "denied",
            adjustment_codes: [ "CO-197:$400.00" ] },
          { claim_identifier: claim.claim_identifier, paid_amount: 0, adjustment_amount: 200.0 }
        ]
      }

      call_processor([ remittance ], adapter: HistoryAdapter.new(history: []))

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "unreadable per-code amount routes to human_review without raising" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-BADCODEAMT")
      assert_nothing_raised do
        process_denial(
          claim_identifier: claim.claim_identifier,
          remittance_identifier: "REM-DWI-BADCODEAMT",
          paid_amount: 0,
          status: "denied",
          adjustment_codes: [ "CO-197:abc" ]
        )
      end

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "balanced denial with explicit adjustment_amount and matching codes stays in authorization" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-CONSIST")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-CONSIST",
        paid_amount: 0,
        status: "denied",
        adjustment_amount: 400.0,
        adjustment_codes: [ "CO-197:$400.00" ]
      )

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "authorization", item.work_queue
      assert_equal "denied", item.outcome
    end
  end

  test "reprocessing does not reopen a closed denial work item" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-CLOSED")
      remittance = denial_remittance(
        remittance_identifier: "REM-DWI-CLOSED",
        claim_identifier: claim.claim_identifier,
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197:$400.00" ]
      )

      call_processor([ remittance ], adapter: HistoryAdapter.new(history: []))
      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      item.update!(status: "closed")

      call_processor([ remittance ], adapter: HistoryAdapter.new(history: []))

      assert_equal 1, Corvid::DenialWorkItem.where(claim_submission: claim).count
      assert_equal "closed", item.reload.status
    end
  end

  test "identifier-less denial with duplicate CO-197 tokens opens one item and reprocessing adds none" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-1")
      remittance = denial_remittance(
        remittance_identifier: "REM-IGNORED",
        claim_identifier: claim.claim_identifier,
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197:$400.00", "CO-197" ]
      ).except(:remittance_identifier)

      assert_nothing_raised { call_processor([ remittance ], adapter: HistoryAdapter.new(history: [])) }
      assert_equal 1, Corvid::DenialWorkItem.where(claim_submission: claim).count

      call_processor([ remittance ], adapter: HistoryAdapter.new(history: []))
      assert_equal 1, Corvid::DenialWorkItem.where(claim_submission: claim).count
    end
  end

  test "per-code amount too large to represent routes to human_review without raising" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-2")
      assert_nothing_raised do
        process_denial(
          claim_identifier: claim.claim_identifier,
          remittance_identifier: "REM-DWI-REVFIND-2",
          paid_amount: 0,
          status: "denied",
          adjustment_codes: [ "CO-197:99999999999999999999.00" ]
        )
      end

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "paid line with invalid UTF-8 adjustment codes processes and marks the claim paid" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-3")
      invalid_codes = [ "\xFF\xFE".b, "CO-45:\xFF".b ]

      assert_nothing_raised do
        process_denial(
          claim_identifier: claim.claim_identifier,
          remittance_identifier: "REM-DWI-REVFIND-3",
          paid_amount: 400,
          status: "paid",
          adjustment_codes: invalid_codes
        )
      end

      assert_equal "paid", claim.reload.status
    end
  end

  test "denied line with full paid_amount and a code without money routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-4")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-REVFIND-4",
        paid_amount: 400,
        status: "denied",
        adjustment_codes: [ "CO-197" ]
      )

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "coded denial amounts exceeding billed with stated adjustment_amount routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-5")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-REVFIND-5",
        paid_amount: 0,
        status: "denied",
        adjustment_amount: 400.0,
        adjustment_codes: [ "CO-197:$900.00", "CO-45" ]
      )

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "balanced denial with CAS and RARC remark codes routes to authorization" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-6")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-REVFIND-6",
        paid_amount: 0,
        status: "denied",
        adjustment_amount: 400.0,
        adjustment_codes: [ "CO-197", "N130" ]
      )

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "authorization", item.work_queue
      assert_equal "denied", item.outcome
      assert_equal %w[CO-197 N130].sort, item.adjustment_codes.sort
    end
  end

  test "identifier-less remittances differing only by payer_name open separate work items" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-7")
      line = {
        claim_identifier: claim.claim_identifier,
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197:$400.00" ]
      }
      remittance_a = {
        payer_name: "Synthetic Payer Alpha",
        payment_date: PAYMENT_DATE,
        total_paid: 0,
        line_items: [ line ]
      }
      remittance_b = remittance_a.deep_dup.merge(payer_name: "Synthetic Payer Beta")

      call_processor([ remittance_a ], adapter: HistoryAdapter.new(history: []))
      call_processor([ remittance_b ], adapter: HistoryAdapter.new(history: []))
      assert_equal 2, Corvid::DenialWorkItem.where(claim_submission: claim).count

      call_processor([ remittance_a ], adapter: HistoryAdapter.new(history: []))
      assert_equal 2, Corvid::DenialWorkItem.where(claim_submission: claim).count
    end
  end

  test "malformed adjustment tokens with overlong digit runs are dropped and route to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-8")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-REVFIND-8",
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "CO-197:$400.00", "MR1234", "6789" ]
      )

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
      assert_equal %w[CO-197], item.adjustment_codes
      refute_includes item.adjustment_codes, "MR1234"
      refute_includes item.adjustment_codes, "6789"
    end
  end

  test "denied_amount explained only by a patient-responsibility code routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-9")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-REVFIND-9",
        paid_amount: 0,
        denied_amount: 400.0,
        adjustment_codes: [ "PR-1" ]
      )

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "patient_responsibility explained only by a non-PR code routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-10")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-REVFIND-10",
        paid_amount: 0,
        patient_responsibility: 400.0,
        status: "denied",
        adjustment_codes: [ "CO-197" ]
      )

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "identifier-less remittance with non-finite total_paid opens one authorization item without raising" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-11")
      remittance = {
        payer_name: "Test Payer",
        payment_date: PAYMENT_DATE,
        total_paid: Float::NAN,
        line_items: [
          { claim_identifier: claim.claim_identifier, paid_amount: 0, status: "denied",
            adjustment_codes: [ "CO-197:$400.00" ] }
        ]
      }

      assert_nothing_raised { call_processor([ remittance ], adapter: HistoryAdapter.new(history: [])) }

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "authorization", item.work_queue
      assert_equal "denied", item.outcome
    end
  end

  test "string-keyed junk line is ignored so a paid symbol-keyed line opens no denial work item" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-12")
      remittance = {
        remittance_identifier: "REM-DWI-REVFIND-12",
        payer_name: "Test Payer",
        payment_date: PAYMENT_DATE,
        total_paid: 400,
        line_items: [
          { claim_identifier: claim.claim_identifier, paid_amount: 400, status: "paid" },
          { "claim_identifier" => claim.claim_identifier, "paid_amount" => "abc" }
        ]
      }

      assert_nothing_raised { call_processor([ remittance ], adapter: HistoryAdapter.new(history: [])) }

      assert_equal "paid", claim.reload.status
      assert_equal 0, Corvid::DenialWorkItem.where(claim_submission: claim).count
    end
  end

  test "partial pay with patient_responsibility and CO code money that over-counts billed routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-13", billed: 100.0)
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-REVFIND-13",
        paid_amount: 80,
        patient_responsibility: 20,
        adjustment_codes: [ "CO-97:$20.00", "PR-1" ]
      )

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "partial pay with adjustment_amount explained only by PR-coded money routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-14", billed: 100.0)
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-REVFIND-14",
        paid_amount: 80,
        adjustment_amount: 20,
        adjustment_codes: [ "PR-1:$20.00", "CO-45" ]
      )

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "denial adjustment_amount not fully explained by non-PR code amounts routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-15", billed: 80.0)
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-REVFIND-15",
        paid_amount: 0,
        adjustment_amount: 80,
        adjustment_codes: [ "PR-1:$20.00", "CO-97" ]
      )

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "denied line with adjustment_amount partly unexplained by non-PR codes routes to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-16")
      process_denial(
        claim_identifier: claim.claim_identifier,
        remittance_identifier: "REM-DWI-REVFIND-16",
        paid_amount: 0,
        status: "denied",
        adjustment_amount: 400.0,
        adjustment_codes: [ "CO-197:$200.00", "PR-1" ]
      )

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "thousands of oversized per-code amounts process without raising and route to human_review" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-17")
      codes = Array.new(9300) { "CO-97:$9999999999999.00" }
      assert_nothing_raised do
        process_denial(
          claim_identifier: claim.claim_identifier,
          remittance_identifier: "REM-DWI-REVFIND-17",
          paid_amount: 0,
          status: "denied",
          adjustment_codes: codes
        )
      end

      items = Corvid::DenialWorkItem.where(claim_submission: claim)
      assert_equal 1, items.count
      item = items.first
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
    end
  end

  test "identifier-less remittances same payer and date with CO-197 then unreadable code amount open two items" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-18")
      adapter = HistoryAdapter.new(history: [])
      shared = { payer_name: "Test Payer", payment_date: PAYMENT_DATE, total_paid: 0 }
      first_remittance = shared.merge(
        line_items: [
          { claim_identifier: claim.claim_identifier, paid_amount: 0, status: "denied",
            adjustment_amount: 400.0, adjustment_codes: [ "CO-197" ] }
        ]
      )
      second_remittance = shared.merge(
        line_items: [
          { claim_identifier: claim.claim_identifier, paid_amount: 0, status: "denied",
            adjustment_amount: 400.0, adjustment_codes: [ "CO-197:abc" ] }
        ]
      )

      call_processor([ first_remittance ], adapter: adapter)
      call_processor([ second_remittance ], adapter: adapter)

      items = Corvid::DenialWorkItem.where(claim_submission: claim).order(:id)
      assert_equal 2, items.count
      assert_equal "authorization", items.first.work_queue
      assert_equal "denied", items.first.outcome
      assert_equal %w[CO-197], items.first.adjustment_codes
      assert_equal "human_review", items.second.work_queue
      assert_equal "needs_human_review", items.second.outcome
    end
  end

  test "identifier-less remittances same payer and date with CO-197 then unshaped free text open two items" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-REVFIND-19")
      note = "see note for member"
      adapter = HistoryAdapter.new(history: [])
      shared = { payer_name: "Test Payer", payment_date: PAYMENT_DATE, total_paid: 0 }
      first_remittance = shared.merge(
        line_items: [
          { claim_identifier: claim.claim_identifier, paid_amount: 0, status: "denied",
            adjustment_amount: 400.0, adjustment_codes: [ "CO-197" ] }
        ]
      )
      second_remittance = shared.merge(
        line_items: [
          { claim_identifier: claim.claim_identifier, paid_amount: 0, status: "denied",
            adjustment_amount: 400.0, adjustment_codes: [ "CO-197", note ] }
        ]
      )

      call_processor([ first_remittance ], adapter: adapter)
      call_processor([ second_remittance ], adapter: adapter)

      items = Corvid::DenialWorkItem.where(claim_submission: claim).order(:id)
      assert_equal 2, items.count
      assert_equal "authorization", items.first.work_queue
      assert_equal "denied", items.first.outcome
      review_item = items.second
      assert_equal "human_review", review_item.work_queue
      assert_equal "needs_human_review", review_item.outcome
      refute_includes review_item.adjustment_codes, note
      refute review_item.attributes.values.any? { |value| value.to_s.include?(note) }
    end
  end

  test "unshaped free-text after a colon is payer text and must not become line money" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-1302-A")
      payer_text = "123456789"
      remittance = denial_remittance(
        remittance_identifier: "REM-IGNORED",
        claim_identifier: claim.claim_identifier,
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "member ref:#{payer_text}" ]
      ).except(:remittance_identifier)

      call_processor([ remittance ], adapter: HistoryAdapter.new(history: []))

      item = Corvid::DenialWorkItem.find_by!(claim_submission: claim)
      assert_equal "human_review", item.work_queue
      assert_equal "needs_human_review", item.outcome
      assert_nil item.adjustment_amount_cents
      refute item.attributes.values.any? { |value| value.to_s.include?(payer_text) }
    end
  end

  test "identifier-less remittances differing only in colon-suffixed payer text dedupe to one item" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-1302-B")
      adapter = HistoryAdapter.new(history: [])
      shared = { payer_name: "Test Payer", payment_date: PAYMENT_DATE, total_paid: 0 }
      line_base = {
        claim_identifier: claim.claim_identifier,
        paid_amount: 0,
        status: "denied",
        adjustment_amount: 400.0
      }
      first_remittance = shared.merge(
        line_items: [
          line_base.merge(adjustment_codes: [ "CO-197", "member ref:123456789" ])
        ]
      )
      second_remittance = shared.merge(
        line_items: [
          line_base.merge(adjustment_codes: [ "CO-197", "member ref:987654321" ])
        ]
      )

      call_processor([ first_remittance ], adapter: adapter)
      call_processor([ second_remittance ], adapter: adapter)

      assert_equal 1, Corvid::DenialWorkItem.where(claim_submission: claim).count
    end
  end

  private

  def call_processor(remittances, adapter:)
    Corvid::RemittanceProcessor.call(remittances, adapter: adapter)
  end

  def process_denial(**line_overrides)
    remittance = denial_remittance(**line_overrides)
    call_processor([ remittance ], adapter: HistoryAdapter.new(history: []))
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

  def denial_remittance(remittance_identifier:, claim_identifier:, payment_date: PAYMENT_DATE, **line_item)
    {
      remittance_identifier: remittance_identifier,
      payer_name: "Test Payer",
      payment_date: payment_date,
      total_paid: line_item[:paid_amount],
      line_items: [ { claim_identifier: claim_identifier, **line_item } ]
    }
  end
end
