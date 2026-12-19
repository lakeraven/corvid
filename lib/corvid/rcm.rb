# frozen_string_literal: true

require_relative "rcm/claim"
require_relative "rcm/acknowledgment"
require_relative "rcm/remittance"
require_relative "rcm/edi_835_reader"
require_relative "rcm/adjustment_reason_codes"
require_relative "rcm/remittance_classifier"
require_relative "rcm/claim_status"
require_relative "rcm/clearinghouse_client"
require_relative "rcm/fixture_clearinghouse_client"
require_relative "rcm/scrub_ruleset"
require_relative "rcm/scrub_checks"
require_relative "rcm/scrubber"
require_relative "rcm/aaa_retry_policy"
require_relative "rcm/payer_circuit_breaker"

module Corvid
  # Revenue cycle management.
  #
  # Phase 0 (this slice) is fixtures and rules and nothing else: plain Ruby, no
  # ActiveRecord, no migrations, no network. It loads and runs without a
  # database, which is what makes it testable today.
  #
  # What is here:
  #   Claim / ClaimLine / Coverage / Diagnosis  — FHIR R4-shaped inputs
  #   Scrubber + ScrubRuleset                   — versioned scrub rules as data
  #   ClaimStatus                               — typed 276/277 claim status
  #   ClearinghouseClient                       — the EDI seam, including later 277CA
  #   FixtureClearinghouseClient                — synthetic 835s and canned acknowledgments and 277s
  #   Edi835Reader                              — X12 835 -> ClaimResponse shapes
  #   AdjustmentReasonCodes                     — CARC/RARC mapping as data
  #   RemittanceClassifier                      — routing, with unmapped -> human
  #   AaaRetryPolicy                            — 271 AAA retry, by class
  #   PayerCircuitBreaker                       — per-payer cooldown, one probe
  #
  # What is deliberately NOT here (wave 2 and later, per the marker issue):
  #   - persistence of any kind (tables, models, the claim event log with #507)
  #   - work queues as durable objects rather than routing destinations
  #   - collections-fee accrual and invoicing
  #   - live clearinghouse transport
  #   - eligibility 270/271 adapter and carve-out routing
  #
  # Two distinctions the whole module is built around, kept in separate files
  # so they cannot blur:
  #
  #   REJECTION — refused at the front door (999/277CA), or later by the payer
  #               on a 277CA after the clearinghouse accepted the claim. Never
  #               adjudicated, fix-and-resubmit. See Acknowledgment. On a
  #               276/277 status inquiry the same fact is category :rejected
  #               (A3, A6, A7, A8). See ClaimStatus.
  #   DENIAL    — adjudicated refusal to pay on the 835, appeal or write off.
  #               See RemittanceClaim. On a 276/277 inquiry only F2 is
  #               category :finalized_denied. See ClaimStatus.
  #
  # A status inquiry is neither of those documents. ClaimStatus reports one
  # category. Only F1 is paid and only F2 is denied, each only with a status
  # code present: without one they are undetermined. A4, F0, F3, F3F, F3N, F4,
  # and the E-codes are undetermined: a human decides. A category code that is
  # not in the table, or is not a valid UTF-8 or US-ASCII String, is
  # undetermined too, and so is a category code with a status code that
  # contradicts it (F1 with 585, F2 with 65) or is not canonical digits —
  # never paid, never denied. No code means :not_found; it is only an answer
  # with no codes and no payer control number.
  module Rcm
  end
end
