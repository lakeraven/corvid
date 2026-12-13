# frozen_string_literal: true

require "minitest/autorun"
require "corvid/rcm"

# Specification for issue #749: a remittance becomes ledger-neutral posting
# entries. Every amount on a balanced claim is posted exactly once, nothing is
# guessed, and a claim the plan cannot account for is reported in `unbalanced`
# with no entries at all. All data here is synthetic.
class Corvid::Rcm::PostingPlanTest < Minitest::Test
  FIXTURES = Corvid::Rcm::FixtureClearinghouseClient::FIXTURE_DIR
  FIXTURE_FILES = Dir.glob(File.join(FIXTURES, "*.835")).sort.freeze

  KINDS = %i[
    payer_payment contractual_adjustment patient_responsibility other_payer
    payer_initiated_reduction reversal unclassified
  ].freeze

  # -- helpers ---------------------------------------------------------------

  def d(value)
    BigDecimal(value)
  end

  def read(scenario)
    Corvid::Rcm::Edi835Reader.read(File.join(FIXTURES, "#{scenario}.835"))
  end

  def plan_for(scenario)
    Corvid::Rcm::PostingPlan.from(read(scenario))
  end

  def adj(group_code, reason_code, amount)
    Corvid::Rcm::Adjustment.new(group_code: group_code, reason_code: reason_code, amount: amount)
  end

  def service(procedure_code, billed, paid, adjustments = [], serviced_date: Date.new(2026, 9, 2))
    Corvid::Rcm::RemittanceService.new(
      procedure_code: procedure_code, billed_amount: billed, paid_amount: paid,
      serviced_date: serviced_date, adjustments: adjustments
    )
  end

  def claim(number, billed:, paid:, status: "1", services: [], adjustments: [])
    Corvid::Rcm::RemittanceClaim.new(
      claim_identifier: "CLM-#{number}", payer_control_number: "PAYER-CTL-#{number}",
      status_code: status, billed_amount: billed, paid_amount: paid,
      services: services, adjustments: adjustments
    )
  end

  def remittance(*claims)
    payment = claims.sum(BigDecimal("0")) do |clm|
      paid = clm.paid_amount
      paid.instance_of?(BigDecimal) && paid.finite? ? paid : BigDecimal("0")
    end
    Corvid::Rcm::Remittance.new(
      remittance_identifier: "REMIT-TEST-9000", payment_amount: payment, claims: claims
    )
  end

  def plan(*claims)
    Corvid::Rcm::PostingPlan.from(remittance(*claims))
  end

  # A balanced one-line claim: billed 200.00 = paid 150.00 + CO-45 50.00.
  def balanced_claim(number = "9099")
    claim(number, billed: d("200.00"), paid: d("150.00"),
                  services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]) ])
  end

  # One comparable row per entry:
  # [claim, payer control, kind, amount, group, reason, procedure code, serviced date]
  def rows(entries)
    entries.map do |entry|
      assert_instance_of BigDecimal, entry.amount, "entry amount must be a BigDecimal: #{entry.inspect}"
      line = entry.service_line
      [ entry.claim_identifier, entry.payer_control_number, entry.kind, entry.amount,
        entry.group_code, entry.reason_code, line&.procedure_code, line&.serviced_date ]
    end
  end

  def assert_not_posted(plan, claim_identifier)
    assert_empty plan.entries.select { |entry| entry.claim_identifier == claim_identifier },
                 "#{claim_identifier} must get no entries"
  end

  def assert_single_unbalanced(plan, number, reason)
    assert_equal 1, plan.unbalanced.length, "expected exactly one unbalanced claim"
    unbalanced = plan.unbalanced.first
    assert_equal "CLM-#{number}", unbalanced.claim_identifier
    assert_equal "PAYER-CTL-#{number}", unbalanced.payer_control_number
    assert_equal reason, unbalanced.reason
    assert_not_posted plan, "CLM-#{number}"
    unbalanced
  end

  def assert_amount_not_determinable(number, **claim_attributes)
    result = plan(claim(number, **claim_attributes), balanced_claim)

    unbalanced = assert_single_unbalanced(result, number, :amount_not_determinable)
    assert_nil unbalanced.difference
    # The other claim in the same remittance is still posted.
    assert_equal [ "CLM-9099" ], result.entries.map(&:claim_identifier).uniq
  end

  # -- every fixture ---------------------------------------------------------

  def test_every_fixture_posts_with_nothing_unbalanced_and_no_amount_lost
    assert_operator FIXTURE_FILES.length, :>=, 11, "expected at least 11 835 fixtures"

    FIXTURE_FILES.each do |path|
      name = File.basename(path)
      remittance = Corvid::Rcm::Edi835Reader.read(path)
      plan = Corvid::Rcm::PostingPlan.from(remittance)

      assert_empty plan.unbalanced, "#{name}: no fixture claim should be unbalanced"
      refute_empty remittance.claims, "#{name}: fixture has no claims"
      assert_equal remittance.claims.map(&:claim_identifier),
                   plan.entries.map(&:claim_identifier).uniq,
                   "#{name}: entries must cover every claim, in claim order"

      plan.entries.each do |entry|
        assert_instance_of BigDecimal, entry.amount, "#{name}: #{entry.inspect}"
        assert_includes KINDS, entry.kind, "#{name}: #{entry.inspect}"
      end

      remittance.claims.each do |clm|
        label = "#{name} #{clm.claim_identifier}"
        entries = plan.entries.select { |entry| entry.claim_identifier == clm.claim_identifier }
        cas_count = clm.adjustments.length + clm.services.sum { |svc| svc.adjustments.length }
        payments, adjustments = entries.partition { |entry| entry.group_code.nil? }
        total = entries.sum(BigDecimal("0"), &:amount)

        assert_equal 1, payments.length, "#{label}: exactly one payment entry"
        assert_same payments.first, entries.first, "#{label}: the payment entry comes first"
        assert_nil payments.first.reason_code, "#{label}: payment entry carries no reason code"
        assert_nil payments.first.service_line, "#{label}: payment entry is claim level"
        assert_equal cas_count, adjustments.length, "#{label}: one entry per CAS adjustment"
        assert(entries.all? { |entry| entry.payer_control_number == clm.payer_control_number },
               "#{label}: payer control number carried on every entry")

        if clm.status_code == "22"
          assert_equal(-clm.billed_amount, total, "#{label}: reversal entries must sum to -billed")
          assert_equal [ :reversal ], entries.map(&:kind).uniq, "#{label}: reversal kinds"
          assert_equal(-clm.paid_amount, payments.first.amount, "#{label}: reversal payment")
        else
          assert_equal clm.billed_amount, total, "#{label}: entries must sum to billed"
          assert_equal :payer_payment, payments.first.kind, "#{label}: payment kind"
          assert_equal clm.paid_amount, payments.first.amount, "#{label}: payment amount"
          refute_includes entries.map(&:kind), :reversal, "#{label}: not a reversal"
        end
      end
    end
  end

  # -- exact entries from fixtures -------------------------------------------

  def test_clean_full_pay_is_a_single_payer_payment
    plan = plan_for("clean_full_pay")

    assert_empty plan.unbalanced
    assert_equal [
      [ "CLM-1001", "PAYER-CTL-1001", :payer_payment, d("200.00"), nil, nil, nil, nil ]
    ], rows(plan.entries)
  end

  def test_partial_pay_posts_payment_contractual_and_patient_responsibility
    plan = plan_for("partial_pay_patient_responsibility")
    date = Date.new(2026, 8, 18)

    assert_empty plan.unbalanced
    assert_equal [
      [ "CLM-1002", "PAYER-CTL-1002", :payer_payment, d("90.00"), nil, nil, nil, nil ],
      [ "CLM-1002", "PAYER-CTL-1002", :contractual_adjustment, d("50.00"), "CO", "45", "90837", date ],
      [ "CLM-1002", "PAYER-CTL-1002", :patient_responsibility, d("30.00"), "PR", "1", "90837", date ],
      [ "CLM-1002", "PAYER-CTL-1002", :patient_responsibility, d("20.00"), "PR", "2", "90837", date ],
      [ "CLM-1002", "PAYER-CTL-1002", :patient_responsibility, d("10.00"), "PR", "3", "90837", date ]
    ], rows(plan.entries)
  end

  def test_bundled_denial_posts_the_co97_on_its_own_service_line
    plan = plan_for("denial_bundled_co97")

    assert_empty plan.unbalanced
    assert_equal [
      [ "CLM-1007", "PAYER-CTL-1007", :payer_payment, d("200.00"), nil, nil, nil, nil ],
      [ "CLM-1007", "PAYER-CTL-1007", :contractual_adjustment, d("45.00"), "CO", "97", "90785",
        Date.new(2026, 8, 25) ]
    ], rows(plan.entries)
  end

  def test_payer_initiated_reduction_fixture_posts_claim_level_pi_and_unclassified_entries
    plan = plan_for("payer_initiated_reduction_pi")
    date = Date.new(2026, 8, 20)

    assert_empty plan.unbalanced
    assert_equal [
      [ "CLM-1010", "PAYER-CTL-1010", :payer_payment, d("180.00"), nil, nil, nil, nil ],
      [ "CLM-1010", "PAYER-CTL-1010", :patient_responsibility, d("10.00"), "PR", "2", nil, nil ],
      [ "CLM-1010", "PAYER-CTL-1010", :contractual_adjustment, d("50.00"), "CO", "45", "90837", date ],
      [ "CLM-1010", "PAYER-CTL-1010", :payer_initiated_reduction, d("30.00"), "PI", "104", "90837", date ],
      [ "CLM-1010", "PAYER-CTL-1010", :unclassified, d("30.00"), "OA", "23", "90785", date ]
    ], rows(plan.entries)
  end

  def test_reversal_fixture_negates_every_amount_and_keeps_the_codes
    plan = plan_for("reversal_clp22")
    date = Date.new(2026, 8, 18)

    assert_empty plan.unbalanced
    assert_equal [
      [ "CLM-1011", "PAYER-CTL-1011", :reversal, d("-90.00"), nil, nil, nil, nil ],
      [ "CLM-1011", "PAYER-CTL-1011", :reversal, d("-50.00"), "CO", "45", "90837", date ],
      [ "CLM-1011", "PAYER-CTL-1011", :reversal, d("-30.00"), "PR", "1", "90837", date ],
      [ "CLM-1011", "PAYER-CTL-1011", :reversal, d("-20.00"), "PR", "2", "90837", date ],
      [ "CLM-1011", "PAYER-CTL-1011", :reversal, d("-10.00"), "PR", "3", "90837", date ]
    ], rows(plan.entries)
    assert_equal d("-200.00"), plan.entries.sum(BigDecimal("0"), &:amount)
  end

  # -- value shapes ----------------------------------------------------------

  def test_entries_service_lines_and_unbalanced_claims_are_the_declared_value_types
    posted = plan_for("partial_pay_patient_responsibility")
    refused = plan(claim("9001", billed: d("100.01"), paid: d("100.00")))

    assert_equal %i[claim_identifier payer_control_number kind amount group_code reason_code service_line],
                 Corvid::Rcm::PostingEntry.members
    assert_equal %i[procedure_code serviced_date], Corvid::Rcm::ServiceLine.members
    assert_equal %i[claim_identifier payer_control_number reason difference],
                 Corvid::Rcm::UnbalancedClaim.members

    assert(posted.entries.all? { |entry| entry.instance_of?(Corvid::Rcm::PostingEntry) })
    assert_equal Corvid::Rcm::ServiceLine.new(procedure_code: "90837", serviced_date: Date.new(2026, 8, 18)),
                 posted.entries.last.service_line
    assert(refused.unbalanced.all? { |item| item.instance_of?(Corvid::Rcm::UnbalancedClaim) })
    assert_equal 1, refused.unbalanced.length
  end

  def test_to_a_is_the_entries
    plan = plan_for("partial_pay_patient_responsibility")

    assert_equal 5, plan.entries.length
    assert_equal plan.entries, plan.to_a
  end

  def test_entries_and_unbalanced_are_frozen
    posted = plan_for("clean_full_pay")
    refused = plan(claim("9001", billed: d("100.01"), paid: d("100.00")))

    assert_predicate posted.entries, :frozen?
    assert_predicate posted.unbalanced, :frozen?
    assert_predicate refused.entries, :frozen?
    assert_predicate refused.unbalanced, :frozen?
    assert_kind_of Array, posted.entries
    assert_kind_of Array, posted.unbalanced
  end

  def test_from_nil_raises_argument_error
    planner = Corvid::Rcm::PostingPlan

    assert_raises(ArgumentError) { planner.from(nil) }
  end

  # -- CAS group mapping -----------------------------------------------------

  def test_other_payer_group_maps_to_other_payer
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9001", billed: d("200.00"), paid: d("120.00"),
                    services: [ service("90837", d("200.00"), d("120.00"), [ adj("OI", "23", d("80.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9001", "PAYER-CTL-9001", :payer_payment, d("120.00"), nil, nil, nil, nil ],
      [ "CLM-9001", "PAYER-CTL-9001", :other_payer, d("80.00"), "OI", "23", "90837", date ]
    ], rows(result.entries)
  end

  def test_unknown_group_is_unclassified_and_still_posted_with_its_amount
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9002", billed: d("200.00"), paid: d("120.00"),
                    services: [ service("90837", d("200.00"), d("120.00"), [ adj("ZZ", "999", d("80.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9002", "PAYER-CTL-9002", :payer_payment, d("120.00"), nil, nil, nil, nil ],
      [ "CLM-9002", "PAYER-CTL-9002", :unclassified, d("80.00"), "ZZ", "999", "90837", date ]
    ], rows(result.entries)
  end

  def test_group_codes_are_never_guessed
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9003", billed: d("200.00"), paid: d("110.00"),
                    services: [
                      service("90837", d("200.00"), d("110.00"), [
                        adj("OA", "23", d("40.00")),
                        adj(nil, "45", d("30.00")),
                        adj("co", "45", d("20.00"))
                      ])
                    ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9003", "PAYER-CTL-9003", :payer_payment, d("110.00"), nil, nil, nil, nil ],
      [ "CLM-9003", "PAYER-CTL-9003", :unclassified, d("40.00"), "OA", "23", "90837", date ],
      [ "CLM-9003", "PAYER-CTL-9003", :unclassified, d("30.00"), nil, "45", "90837", date ],
      [ "CLM-9003", "PAYER-CTL-9003", :unclassified, d("20.00"), "co", "45", "90837", date ]
    ], rows(result.entries)
  end

  # -- ordering --------------------------------------------------------------

  def test_entries_run_in_claim_order_then_payment_claim_cas_and_service_cas
    first_date = Date.new(2026, 9, 2)
    second_date = Date.new(2026, 9, 3)
    result = plan(
      claim("9004", billed: d("300.00"), paid: d("180.00"),
                    adjustments: [ adj("PR", "2", d("10.00")), adj("PI", "104", d("5.00")) ],
                    services: [
                      service("90837", d("200.00"), d("125.00"),
                              [ adj("CO", "45", d("50.00")), adj("PR", "3", d("25.00")) ]),
                      service("90785", d("100.00"), d("70.00"), [ adj("OI", "23", d("30.00")) ],
                              serviced_date: second_date)
                    ]),
      balanced_claim("9005")
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9004", "PAYER-CTL-9004", :payer_payment, d("180.00"), nil, nil, nil, nil ],
      [ "CLM-9004", "PAYER-CTL-9004", :patient_responsibility, d("10.00"), "PR", "2", nil, nil ],
      [ "CLM-9004", "PAYER-CTL-9004", :payer_initiated_reduction, d("5.00"), "PI", "104", nil, nil ],
      [ "CLM-9004", "PAYER-CTL-9004", :contractual_adjustment, d("50.00"), "CO", "45", "90837", first_date ],
      [ "CLM-9004", "PAYER-CTL-9004", :patient_responsibility, d("25.00"), "PR", "3", "90837", first_date ],
      [ "CLM-9004", "PAYER-CTL-9004", :other_payer, d("30.00"), "OI", "23", "90785", second_date ],
      [ "CLM-9005", "PAYER-CTL-9005", :payer_payment, d("150.00"), nil, nil, nil, nil ],
      [ "CLM-9005", "PAYER-CTL-9005", :contractual_adjustment, d("50.00"), "CO", "45", "90837", first_date ]
    ], rows(result.entries)
  end

  def test_claim_without_service_lines_posts_its_claim_level_entries
    result = plan(
      claim("9006", billed: d("100.00"), paid: d("80.00"), adjustments: [ adj("PR", "3", d("20.00")) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9006", "PAYER-CTL-9006", :payer_payment, d("80.00"), nil, nil, nil, nil ],
      [ "CLM-9006", "PAYER-CTL-9006", :patient_responsibility, d("20.00"), "PR", "3", nil, nil ]
    ], rows(result.entries)
  end

  # -- balance rule ----------------------------------------------------------

  def test_claim_off_by_one_cent_is_unbalanced_and_the_other_claim_is_still_posted
    result = plan(
      claim("9001", billed: d("100.01"), paid: d("60.00"),
                    services: [ service("90837", d("100.01"), d("60.00"), [ adj("CO", "45", d("40.00")) ]) ]),
      balanced_claim("9002")
    )

    unbalanced = assert_single_unbalanced(result, "9001", :claim_does_not_balance)
    assert_instance_of BigDecimal, unbalanced.difference
    assert_equal d("0.01"), unbalanced.difference
    assert_equal [
      [ "CLM-9002", "PAYER-CTL-9002", :payer_payment, d("150.00"), nil, nil, nil, nil ],
      [ "CLM-9002", "PAYER-CTL-9002", :contractual_adjustment, d("50.00"), "CO", "45", "90837",
        Date.new(2026, 9, 2) ]
    ], rows(result.entries)
  end

  def test_overexplained_claim_reports_a_negative_difference
    result = plan(
      claim("9003", billed: d("100.00"), paid: d("60.00"),
                    services: [ service("90837", d("100.00"), d("60.00"), [ adj("CO", "45", d("40.01")) ]) ])
    )

    unbalanced = assert_single_unbalanced(result, "9003", :claim_does_not_balance)
    assert_equal d("-0.01"), unbalanced.difference
    assert_empty result.entries
  end

  def test_service_line_that_does_not_balance_though_the_claim_total_does
    # Claim: 300.00 = 200.00 + (40.00 + 60.00). Line 1 is 10.00 short, line 2
    # is 10.00 over, so the claim total hides both.
    result = plan(
      claim("9004", billed: d("300.00"), paid: d("200.00"),
                    services: [
                      service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("40.00")) ]),
                      service("90785", d("100.00"), d("50.00"), [ adj("CO", "45", d("60.00")) ])
                    ])
    )

    unbalanced = assert_single_unbalanced(result, "9004", :service_line_does_not_balance)
    assert_instance_of BigDecimal, unbalanced.difference
    assert_equal d("10.00"), unbalanced.difference
    assert_empty result.entries
  end

  def test_service_lines_that_do_not_sum_to_the_claim_billed_amount
    # Claim: 250.00 = 150.00 + PR-2 50.00 (claim level) + CO-45 50.00 (line).
    # The one line balances on its own, but only 200.00 of 250.00 is itemised.
    result = plan(
      claim("9005", billed: d("250.00"), paid: d("150.00"),
                    adjustments: [ adj("PR", "2", d("50.00")) ],
                    services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]) ])
    )

    unbalanced = assert_single_unbalanced(result, "9005", :service_lines_do_not_sum_to_claim)
    assert_instance_of BigDecimal, unbalanced.difference
    assert_equal d("50.00"), unbalanced.difference
    assert_empty result.entries
  end

  def test_claim_balance_is_checked_before_service_lines
    # Fails the claim check (5.00) and the line check (5.00) and the line sum
    # (50.00); only the first failure is reported, once.
    result = plan(
      claim("9006", billed: d("250.00"), paid: d("150.00"),
                    adjustments: [ adj("PR", "2", d("50.00")) ],
                    services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("45.00")) ]) ])
    )

    unbalanced = assert_single_unbalanced(result, "9006", :claim_does_not_balance)
    assert_equal d("5.00"), unbalanced.difference
  end

  # -- amounts that cannot be determined -------------------------------------

  def test_nil_paid_amount_is_not_determinable_and_never_treated_as_zero
    # With paid read as 0 this claim would "balance" (200.00 = 0 + 200.00).
    assert_amount_not_determinable(
      "9001", billed: d("200.00"), paid: nil,
              services: [ service("90837", d("200.00"), d("0.00"), [ adj("CO", "45", d("200.00")) ]) ]
    )
  end

  def test_float_adjustment_amount_is_not_determinable
    assert_amount_not_determinable(
      "9002", billed: d("200.00"), paid: d("150.00"),
              services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", 50.0) ]) ]
    )
  end

  def test_integer_billed_amount_is_not_determinable
    assert_amount_not_determinable(
      "9003", billed: 200, paid: d("150.00"),
              services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]) ]
    )
  end

  def test_nan_amount_is_not_determinable
    assert_amount_not_determinable(
      "9004", billed: d("200.00"), paid: d("NaN"),
              services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]) ]
    )
  end

  def test_infinite_amount_is_not_determinable
    assert_amount_not_determinable(
      "9005", billed: d("Infinity"), paid: d("150.00"),
              services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]) ]
    )
  end

  def test_string_amount_is_not_determinable
    assert_amount_not_determinable(
      "9006", billed: d("200.00"), paid: d("150.00"),
              services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", "50.00") ]) ]
    )
  end

  def test_nil_claim_level_adjustment_amount_is_not_determinable
    # With the PR-2 read as 0 the claim would balance and the amount vanish.
    assert_amount_not_determinable(
      "9007", billed: d("200.00"), paid: d("150.00"),
              adjustments: [ adj("PR", "2", nil) ],
              services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]) ]
    )
  end

  def test_non_decimal_service_line_amounts_are_not_determinable
    assert_amount_not_determinable(
      "9008", billed: d("200.00"), paid: d("150.00"),
              services: [ service("90837", 200.0, d("150.00"), [ adj("CO", "45", d("50.00")) ]) ]
    )
    assert_amount_not_determinable(
      "9009", billed: d("200.00"), paid: d("150.00"),
              services: [ service("90837", d("200.00"), nil, [ adj("CO", "45", d("50.00")) ]) ]
    )
  end

  # -- reversals -------------------------------------------------------------

  def test_hand_built_reversal_negates_claim_level_and_service_level_amounts
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9001", status: "22", billed: d("200.00"), paid: d("120.00"),
                    adjustments: [ adj("PR", "2", d("10.00")) ],
                    services: [
                      service("90837", d("200.00"), d("130.00"),
                              [ adj("CO", "45", d("50.00")), adj("ZZ", "999", d("20.00")) ])
                    ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9001", "PAYER-CTL-9001", :reversal, d("-120.00"), nil, nil, nil, nil ],
      [ "CLM-9001", "PAYER-CTL-9001", :reversal, d("-10.00"), "PR", "2", nil, nil ],
      [ "CLM-9001", "PAYER-CTL-9001", :reversal, d("-50.00"), "CO", "45", "90837", date ],
      [ "CLM-9001", "PAYER-CTL-9001", :reversal, d("-20.00"), "ZZ", "999", "90837", date ]
    ], rows(result.entries)
  end

  def test_reversal_with_negative_paid_amount_is_not_posted
    # The payer already negated: the plan refuses to guess and negate again.
    result = plan(
      claim("9002", status: "22", billed: d("-200.00"), paid: d("-90.00"),
                    services: [ service("90837", d("-200.00"), d("-90.00"), [ adj("CO", "45", d("-110.00")) ]) ]),
      balanced_claim("9003")
    )

    unbalanced = assert_single_unbalanced(result, "9002", :reversal_sign_ambiguous)
    assert_nil unbalanced.difference
    assert_equal [ "CLM-9003" ], result.entries.map(&:claim_identifier).uniq
  end

  def test_reversal_with_only_a_negative_adjustment_is_not_posted
    # Balances (200.00 = 250.00 + -50.00) but one sign is already flipped.
    result = plan(
      claim("9004", status: "22", billed: d("200.00"), paid: d("250.00"),
                    services: [ service("90837", d("200.00"), d("250.00"), [ adj("CO", "45", d("-50.00")) ]) ])
    )

    unbalanced = assert_single_unbalanced(result, "9004", :reversal_sign_ambiguous)
    assert_nil unbalanced.difference
    assert_empty result.entries
  end

  # -- zero pay and exact decimals -------------------------------------------

  def test_zero_paid_denial_still_yields_a_zero_payer_payment_entry
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9001", status: "4", billed: d("200.00"), paid: d("0.00"),
                    services: [ service("90837", d("200.00"), d("0.00"), [ adj("CO", "50", d("200.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9001", "PAYER-CTL-9001", :payer_payment, d("0"), nil, nil, nil, nil ],
      [ "CLM-9001", "PAYER-CTL-9001", :contractual_adjustment, d("200.00"), "CO", "50", "90837", date ]
    ], rows(result.entries)
  end

  def test_decimal_amounts_compare_exactly
    # 0.1 + 0.2 != 0.3 in binary floating point; the plan must not go there.
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9002", billed: d("0.30"), paid: d("0.10"),
                    services: [ service("90837", d("0.30"), d("0.10"), [ adj("CO", "45", d("0.20")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9002", "PAYER-CTL-9002", :payer_payment, d("0.10"), nil, nil, nil, nil ],
      [ "CLM-9002", "PAYER-CTL-9002", :contractual_adjustment, d("0.20"), "CO", "45", "90837", date ]
    ], rows(result.entries)
    assert_equal d("0.30"), result.entries.sum(BigDecimal("0"), &:amount)
  end
end
