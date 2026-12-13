# frozen_string_literal: true

require "minitest/autorun"
require "corvid/rcm"

# Specification for issue #749: a remittance becomes ledger-neutral posting
# entries. Every amount on a balanced claim is posted exactly once, nothing is
# guessed, and a claim the plan cannot identify, read or account for is
# reported in `unbalanced` with no entries at all, and it holds back every
# other claim that shares its claim identifier. A remittance that is not a
# remittance raises instead of yielding an empty, clean-looking plan. All data
# here is synthetic.
class Corvid::Rcm::PostingPlanTest < Minitest::Test
  FIXTURES = Corvid::Rcm::FixtureClearinghouseClient::FIXTURE_DIR
  FIXTURE_FILES = Dir.glob(File.join(FIXTURES, "*.835")).sort.freeze

  KINDS = %i[
    payer_payment contractual_adjustment patient_responsibility other_payer
    payer_initiated_reduction reversal unclassified
  ].freeze

  # Stand-ins that quack like the real value types but are not them.
  LookalikeAdjustment = Struct.new(:group_code, :reason_code, :amount, :quantity)
  LookalikeService = Struct.new(:procedure_code, :billed_amount, :paid_amount, :serviced_date, :adjustments)
  LookalikeClaimStruct = Struct.new(*Corvid::Rcm::RemittanceClaim.members, keyword_init: true)
  LookalikeClaimData = Data.define(*Corvid::Rcm::RemittanceClaim.members)
  ArraySubclass = Class.new(Array)
  StringSubclass = Class.new(String)

  # CLP02 statuses that carry money to post; "22" is the reversal.
  POSTABLE_STATUSES = %w[1 2 3 4 19 20 21 22].freeze
  NON_REVERSAL_POSTABLE_STATUSES = (POSTABLE_STATUSES - %w[22]).freeze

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

  def claim(number, billed:, paid:, status: "1", services: [], adjustments: [],
            identifier: "CLM-#{number}", control: "PAYER-CTL-#{number}")
    Corvid::Rcm::RemittanceClaim.new(
      claim_identifier: identifier, payer_control_number: control,
      status_code: status, billed_amount: billed, paid_amount: paid,
      services: services, adjustments: adjustments
    )
  end

  def remittance_of(claims)
    Corvid::Rcm::Remittance.new(
      remittance_identifier: "REMIT-TEST-9000", payment_amount: BigDecimal("0"), claims: claims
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
    claim(number, **sound)
  end

  # Attributes of that balanced claim, for tests that break exactly one thing.
  def sound(**overrides)
    { billed: d("200.00"), paid: d("150.00"),
      services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]) ] }.merge(overrides)
  end

  # The same claim as a well-formed reversal: every amount negated by the payer.
  def sound_reversal(**overrides)
    { status: "22", billed: d("-200.00"), paid: d("-150.00"),
      services: [ service("90837", d("-200.00"), d("-150.00"), [ adj("CO", "45", d("-50.00")) ]) ] }.merge(overrides)
  end

  def balanced_rows(number = "9099")
    [
      [ "CLM-#{number}", "PAYER-CTL-#{number}", :payer_payment, d("150.00"), nil, nil, nil, nil ],
      [ "CLM-#{number}", "PAYER-CTL-#{number}", :contractual_adjustment, d("50.00"), "CO", "45", "90837",
        Date.new(2026, 9, 2) ]
    ]
  end

  def assert_well_formed(entries, label = nil)
    entries.each do |entry|
      assert_instance_of BigDecimal, entry.amount, "#{label} entry amount must be a BigDecimal: #{entry.inspect}"
      assert_includes KINDS, entry.kind, "#{label} entry kind must be a known kind: #{entry.inspect}"
    end
  end

  # One comparable row per entry:
  # [claim, payer control, kind, amount, group, reason, procedure code, serviced date]
  def rows(entries)
    assert_well_formed(entries)
    entries.map do |entry|
      line = entry.service_line
      [ entry.claim_identifier, entry.payer_control_number, entry.kind, entry.amount,
        entry.group_code, entry.reason_code, line&.procedure_code, line&.serviced_date ]
    end
  end

  def assert_not_posted(plan, number)
    assert_empty plan.entries.select { |entry| entry.payer_control_number == "PAYER-CTL-#{number}" },
                 "PAYER-CTL-#{number} must get no entries"
  end

  def assert_single_unbalanced(plan, number, reason, label = nil)
    assert_equal 1, plan.unbalanced.length, "#{label} expected exactly one unbalanced claim".strip
    unbalanced = plan.unbalanced.first
    assert_equal "PAYER-CTL-#{number}", unbalanced.payer_control_number, label
    assert_equal reason, unbalanced.reason, label
    assert_not_posted plan, number
    unbalanced
  end

  def assert_single_unbalanced_claim(plan, number, reason)
    unbalanced = assert_single_unbalanced(plan, number, reason)
    assert_equal "CLM-#{number}", unbalanced.claim_identifier
    unbalanced
  end

  # The claim is refused with `reason` and no difference, and the sound claim
  # next to it in the same remittance is still posted in full.
  def assert_refused_without_difference(reason, number, label = nil, **claim_attributes)
    result = plan(claim(number, **claim_attributes), balanced_claim)

    unbalanced = assert_single_unbalanced(result, number, reason, label)
    assert_nil unbalanced.difference, label
    assert_equal balanced_rows, rows(result.entries), label
  end

  def assert_amount_not_determinable(number, **claim_attributes)
    assert_refused_without_difference(:amount_not_determinable, number, **claim_attributes)
  end

  def assert_claim_not_determinable(number, label = nil, **claim_attributes)
    assert_refused_without_difference(:claim_not_determinable, number, label, **claim_attributes)
  end

  def assert_claim_status_not_postable(number, label = nil, **claim_attributes)
    assert_refused_without_difference(:claim_status_not_postable, number, label, **claim_attributes)
  end

  # Every claim of the plan that is refused, in claim order:
  # [claim, payer control, reason, difference]
  def refusals(plan)
    plan.unbalanced.map do |item|
      [ item.claim_identifier, item.payer_control_number, item.reason, item.difference ]
    end
  end

  def assert_reversal_sign_ambiguous(number, **claim_attributes)
    assert_refused_without_difference(:reversal_sign_ambiguous, number, status: "22", **claim_attributes)
  end

  def assert_negative_amount_not_reversal(number, label = nil, **claim_attributes)
    assert_refused_without_difference(:negative_amount_not_reversal, number, label, **claim_attributes)
  end

  # A String the plan cannot read: its bytes are not valid UTF-8.
  def unreadable(prefix)
    value = "#{prefix}\xFF".dup.force_encoding("UTF-8")

    refute_predicate value, :valid_encoding?
    value
  end

  def assert_malformed_remittance(remittance, label)
    planner = Corvid::Rcm::PostingPlan

    assert_raises(ArgumentError, "#{label} must raise ArgumentError") { planner.from(remittance) }
  end

  # -- every fixture ---------------------------------------------------------

  def test_every_fixture_posts_with_nothing_unbalanced_and_no_amount_lost
    assert_operator FIXTURE_FILES.length, :>=, 11, "expected at least 11 835 fixtures"

    FIXTURE_FILES.each do |path|
      name = File.basename(path)
      remittance = Corvid::Rcm::Edi835Reader.read(path)
      plan = Corvid::Rcm::PostingPlan.from(remittance)
      # Two CLP loops may share a claim identifier (a reversal and its
      # correction), so a claim is keyed by identifier AND payer control number.
      key = ->(item) { [ item.claim_identifier, item.payer_control_number ] }
      claim_keys = remittance.claims.map(&key)

      assert_empty plan.unbalanced, "#{name}: no fixture claim should be unbalanced"
      refute_empty remittance.claims, "#{name}: fixture has no claims"
      assert_equal claim_keys.uniq, claim_keys, "#{name}: fixture claims must be distinguishable"
      assert_equal claim_keys, plan.entries.map(&key).uniq, "#{name}: entries must cover every claim, in claim order"
      assert_well_formed plan.entries, name

      remittance.claims.each do |clm|
        label = "#{name} #{key.call(clm).join(' / ')}"
        entries = plan.entries.select { |entry| key.call(entry) == key.call(clm) }
        cas_count = clm.adjustments.length + clm.services.sum { |svc| svc.adjustments.length }
        payments, adjustments = entries.partition { |entry| entry.reason_code.nil? }

        assert_equal 1, payments.length, "#{label}: exactly one entry without a reason code, the payment"
        assert_same payments.first, entries.first, "#{label}: the payment entry comes first"
        assert_nil payments.first.group_code, "#{label}: payment entry carries no group code"
        assert_nil payments.first.service_line, "#{label}: payment entry is claim level"
        assert_equal clm.paid_amount, payments.first.amount, "#{label}: payment amount is the 835 amount"
        assert_equal cas_count, adjustments.length, "#{label}: one entry per CAS adjustment"
        # The same invariant for every claim, reversal included.
        assert_equal clm.billed_amount, entries.sum(BigDecimal("0"), &:amount),
                     "#{label}: entries must sum to billed"

        if clm.status_code == "22"
          assert_equal [ :reversal ], entries.map(&:kind).uniq, "#{label}: reversal kinds"
        else
          assert_equal :payer_payment, payments.first.kind, "#{label}: payment kind"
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

  def test_payer_initiated_reduction_fixture_posts_pi_and_other_adjustment_entries
    plan = plan_for("payer_initiated_reduction_pi")
    date = Date.new(2026, 8, 20)

    assert_empty plan.unbalanced
    assert_equal [
      [ "CLM-1010", "PAYER-CTL-1010", :payer_payment, d("180.00"), nil, nil, nil, nil ],
      [ "CLM-1010", "PAYER-CTL-1010", :patient_responsibility, d("10.00"), "PR", "2", nil, nil ],
      [ "CLM-1010", "PAYER-CTL-1010", :contractual_adjustment, d("50.00"), "CO", "45", "90837", date ],
      [ "CLM-1010", "PAYER-CTL-1010", :payer_initiated_reduction, d("30.00"), "PI", "104", "90837", date ],
      [ "CLM-1010", "PAYER-CTL-1010", :other_payer, d("30.00"), "OA", "23", "90785", date ]
    ], rows(plan.entries)
  end

  def test_reversal_fixture_posts_the_reversal_as_sent_and_then_the_correction
    plan = plan_for("reversal_clp22")
    date = Date.new(2026, 8, 18)
    total_for = lambda do |payer_control_number|
      plan.entries.select { |entry| entry.payer_control_number == payer_control_number }
          .sum(BigDecimal("0"), &:amount)
    end

    assert_empty plan.unbalanced
    assert_equal [
      [ "CLM-1011", "PAYER-CTL-1011", :reversal, d("-90.00"), nil, nil, nil, nil ],
      [ "CLM-1011", "PAYER-CTL-1011", :reversal, d("-50.00"), "CO", "45", "90837", date ],
      [ "CLM-1011", "PAYER-CTL-1011", :reversal, d("-30.00"), "PR", "1", "90837", date ],
      [ "CLM-1011", "PAYER-CTL-1011", :reversal, d("-20.00"), "PR", "2", "90837", date ],
      [ "CLM-1011", "PAYER-CTL-1011", :reversal, d("-10.00"), "PR", "3", "90837", date ],
      [ "CLM-1011", "PAYER-CTL-1012", :payer_payment, d("100.00"), nil, nil, nil, nil ],
      [ "CLM-1011", "PAYER-CTL-1012", :contractual_adjustment, d("50.00"), "CO", "45", "90837", date ],
      [ "CLM-1011", "PAYER-CTL-1012", :patient_responsibility, d("30.00"), "PR", "1", "90837", date ],
      [ "CLM-1011", "PAYER-CTL-1012", :patient_responsibility, d("20.00"), "PR", "2", "90837", date ]
    ], rows(plan.entries)
    assert_equal d("-200.00"), total_for.call("PAYER-CTL-1011")
    assert_equal d("200.00"), total_for.call("PAYER-CTL-1012")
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

  def test_new_is_private_so_a_plan_only_comes_from_a_validated_remittance
    planner = Corvid::Rcm::PostingPlan

    assert_raises(NoMethodError) { planner.new([]) }
    assert_raises(NoMethodError) { planner.new([ balanced_claim ]) }
    refute_includes planner.public_methods(false), :new
  end

  def test_every_amount_is_a_big_decimal_and_every_kind_is_known
    # One plan with every kind in it: payment, each CAS group, an unknown
    # group, and a reversal with a zero payment.
    result = plan(
      claim("9001", billed: d("300.00"), paid: d("100.00"),
                    adjustments: [ adj("PR", "2", d("10.00")), adj("PI", "104", d("20.00")) ],
                    services: [
                      service("90837", d("300.00"), d("130.00"),
                              [ adj("CO", "45", d("50.00")), adj("OA", "23", d("60.00")),
                                adj("OI", "23", d("40.00")), adj("CO", "45", d("0.00")),
                                adj(nil, "45", d("20.00")) ])
                    ]),
      claim("9002", status: "22", billed: d("-200.00"), paid: d("0.00"),
                    services: [ service("90837", d("-200.00"), d("0.00"), [ adj("CO", "50", d("-200.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal 10, result.entries.length
    assert(result.entries.all? { |entry| entry.amount.instance_of?(BigDecimal) })
    assert_empty result.entries.map(&:kind) - KINDS
    assert_equal KINDS.sort, result.entries.map(&:kind).uniq.sort
  end

  # -- malformed remittance --------------------------------------------------

  def test_from_nil_raises_argument_error
    assert_malformed_remittance nil, "nil"
  end

  def test_from_something_that_is_not_a_remittance_raises_argument_error
    assert_malformed_remittance "x", "a String"
    assert_malformed_remittance Object.new, "an object without claims"
  end

  def test_from_a_remittance_whose_claims_are_not_an_array_raises_argument_error
    # Never an empty, clean-looking plan for a remittance that could not be read.
    assert_malformed_remittance remittance_of(nil), "claims nil"
    assert_malformed_remittance remittance_of({}), "claims as an empty Hash"
    assert_malformed_remittance remittance_of({ "CLM-9001" => balanced_claim("9001") }), "claims as a Hash"
  end

  def test_from_a_remittance_with_an_element_that_is_not_a_claim_raises_argument_error
    assert_malformed_remittance remittance_of([ nil ]), "a nil claim"
    assert_malformed_remittance remittance_of([ balanced_claim("9001"), nil ]), "a nil after a claim"
    assert_malformed_remittance remittance_of([ balanced_claim("9001"), "CLM-9002" ]), "a String claim"
    assert_malformed_remittance remittance_of([ balanced_claim("9001"), [ balanced_claim("9002") ] ]),
                                "a nested Array of claims"
  end

  def test_from_a_remittance_with_an_element_that_only_looks_like_a_claim_raises_argument_error
    # Same members and the same values as a sound claim, but not a RemittanceClaim.
    attributes = balanced_claim("9001").to_h
    as_struct = LookalikeClaimStruct.new(**attributes)
    as_data = LookalikeClaimData.new(**attributes)

    assert_equal Corvid::Rcm::RemittanceClaim.members, as_struct.members
    assert_equal Corvid::Rcm::RemittanceClaim.members, as_data.members
    assert_malformed_remittance remittance_of([ as_struct ]), "a Struct lookalike claim"
    assert_malformed_remittance remittance_of([ as_data ]), "a Data lookalike claim"
    assert_malformed_remittance remittance_of([ balanced_claim("9002"), as_struct ]), "a lookalike after a claim"
    assert_malformed_remittance remittance_of([ as_data, balanced_claim("9002") ]), "a lookalike before a claim"
  end

  def test_from_a_remittance_with_zero_claims_is_an_empty_plan
    result = Corvid::Rcm::PostingPlan.from(remittance_of([]))

    assert_empty result.entries
    assert_empty result.unbalanced
    assert_predicate result.entries, :frozen?
    assert_predicate result.unbalanced, :frozen?
  end

  # -- CAS group mapping -----------------------------------------------------

  def test_other_payer_group_maps_to_other_payer
    # Owner decision on the issue: X12 group OA, not OI, is :other_payer.
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9001", billed: d("200.00"), paid: d("120.00"),
                    services: [ service("90837", d("200.00"), d("120.00"), [ adj("OA", "23", d("80.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9001", "PAYER-CTL-9001", :payer_payment, d("120.00"), nil, nil, nil, nil ],
      [ "CLM-9001", "PAYER-CTL-9001", :other_payer, d("80.00"), "OA", "23", "90837", date ]
    ], rows(result.entries)
  end

  def test_oi_group_is_unclassified
    # OI was the issue's first wording for :other_payer; it is not in the mapping.
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9011", billed: d("200.00"), paid: d("120.00"),
                    services: [ service("90837", d("200.00"), d("120.00"), [ adj("OI", "23", d("80.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9011", "PAYER-CTL-9011", :payer_payment, d("120.00"), nil, nil, nil, nil ],
      [ "CLM-9011", "PAYER-CTL-9011", :unclassified, d("80.00"), "OI", "23", "90837", date ]
    ], rows(result.entries)
  end

  def test_the_four_mapped_groups_and_nothing_else
    groups = [ "CO", "PR", "OA", "PI", "OI", "CR", "ZZ" ]
    line = service("90837", d("70.00"), d("0.00"), groups.map { |group| adj(group, "23", d("10.00")) })
    result = plan(claim("9012", billed: d("70.00"), paid: d("0.00"), services: [ line ]))

    assert_empty result.unbalanced
    assert_equal [
      [ nil, :payer_payment ], [ "CO", :contractual_adjustment ], [ "PR", :patient_responsibility ],
      [ "OA", :other_payer ], [ "PI", :payer_initiated_reduction ],
      [ "OI", :unclassified ], [ "CR", :unclassified ], [ "ZZ", :unclassified ]
    ], rows(result.entries).map { |row| [ row[4], row[2] ] }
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
    # Exact match only: no trimming, no case folding, no default. The group
    # code is carried on the entry exactly as it arrived.
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9003", billed: d("200.00"), paid: d("100.00"),
                    services: [
                      service("90837", d("200.00"), d("100.00"), [
                        adj("OI", "23", d("25.00")),
                        adj("oa", "23", d("15.00")),
                        adj(nil, "45", d("30.00")),
                        adj("co", "45", d("20.00")),
                        adj("CO ", "45", d("5.00")),
                        adj(" CO", "45", d("3.00")),
                        adj("", "45", d("2.00"))
                      ])
                    ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9003", "PAYER-CTL-9003", :payer_payment, d("100.00"), nil, nil, nil, nil ],
      [ "CLM-9003", "PAYER-CTL-9003", :unclassified, d("25.00"), "OI", "23", "90837", date ],
      [ "CLM-9003", "PAYER-CTL-9003", :unclassified, d("15.00"), "oa", "23", "90837", date ],
      [ "CLM-9003", "PAYER-CTL-9003", :unclassified, d("30.00"), nil, "45", "90837", date ],
      [ "CLM-9003", "PAYER-CTL-9003", :unclassified, d("20.00"), "co", "45", "90837", date ],
      [ "CLM-9003", "PAYER-CTL-9003", :unclassified, d("5.00"), "CO ", "45", "90837", date ],
      [ "CLM-9003", "PAYER-CTL-9003", :unclassified, d("3.00"), " CO", "45", "90837", date ],
      [ "CLM-9003", "PAYER-CTL-9003", :unclassified, d("2.00"), "", "45", "90837", date ]
    ], rows(result.entries)
  end

  def test_symbol_group_code_is_unclassified_and_kept_as_the_symbol
    # :CO is not "CO": no to_s, and the entry carries what arrived.
    result = plan(
      claim("9005", billed: d("200.00"), paid: d("150.00"),
                    services: [ service("90837", d("200.00"), d("150.00"), [ adj(:CO, "45", d("50.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9005", "PAYER-CTL-9005", :payer_payment, d("150.00"), nil, nil, nil, nil ],
      [ "CLM-9005", "PAYER-CTL-9005", :unclassified, d("50.00"), :CO, "45", "90837", Date.new(2026, 9, 2) ]
    ], rows(result.entries)
    assert_instance_of Symbol, result.entries.last.group_code
  end

  def test_reason_codes_are_carried_exactly_as_sent_and_never_stripped
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9004", billed: d("200.00"), paid: d("140.00"),
                    adjustments: [ adj("PR", "2 ", d("10.00")) ],
                    services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", " 45", d("50.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9004", "PAYER-CTL-9004", :payer_payment, d("140.00"), nil, nil, nil, nil ],
      [ "CLM-9004", "PAYER-CTL-9004", :patient_responsibility, d("10.00"), "PR", "2 ", nil, nil ],
      [ "CLM-9004", "PAYER-CTL-9004", :contractual_adjustment, d("50.00"), "CO", " 45", "90837", date ]
    ], rows(result.entries)
    assert_equal " 45", result.entries.last.reason_code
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
                      service("90785", d("100.00"), d("70.00"), [ adj("OA", "23", d("30.00")) ],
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
      [ "CLM-9004", "PAYER-CTL-9004", :other_payer, d("30.00"), "OA", "23", "90785", second_date ],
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

  def test_zero_amount_adjustments_are_kept_as_their_own_entries
    # One entry per CAS, even when it moves no money.
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9007", billed: d("200.00"), paid: d("150.00"),
                    adjustments: [ adj("PR", "2", d("0.00")) ],
                    services: [
                      service("90837", d("200.00"), d("150.00"),
                              [ adj("CO", "45", d("0.00")), adj("PR", "1", d("50.00")) ])
                    ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9007", "PAYER-CTL-9007", :payer_payment, d("150.00"), nil, nil, nil, nil ],
      [ "CLM-9007", "PAYER-CTL-9007", :patient_responsibility, d("0"), "PR", "2", nil, nil ],
      [ "CLM-9007", "PAYER-CTL-9007", :contractual_adjustment, d("0"), "CO", "45", "90837", date ],
      [ "CLM-9007", "PAYER-CTL-9007", :patient_responsibility, d("50.00"), "PR", "1", "90837", date ]
    ], rows(result.entries)
  end

  # -- balance rule ----------------------------------------------------------

  def test_claim_off_by_one_cent_is_unbalanced_and_the_other_claim_is_still_posted
    result = plan(
      claim("9001", billed: d("100.01"), paid: d("60.00"),
                    services: [ service("90837", d("100.01"), d("60.00"), [ adj("CO", "45", d("40.00")) ]) ]),
      balanced_claim("9002")
    )

    unbalanced = assert_single_unbalanced_claim(result, "9001", :claim_does_not_balance)
    assert_instance_of BigDecimal, unbalanced.difference
    assert_equal d("0.01"), unbalanced.difference
    assert_equal balanced_rows("9002"), rows(result.entries)
  end

  def test_overexplained_claim_reports_a_negative_difference
    result = plan(
      claim("9003", billed: d("100.00"), paid: d("60.00"),
                    services: [ service("90837", d("100.00"), d("60.00"), [ adj("CO", "45", d("40.01")) ]) ])
    )

    unbalanced = assert_single_unbalanced_claim(result, "9003", :claim_does_not_balance)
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

    unbalanced = assert_single_unbalanced_claim(result, "9004", :service_line_does_not_balance)
    assert_instance_of BigDecimal, unbalanced.difference
    assert_equal d("10.00"), unbalanced.difference
    assert_empty result.entries
  end

  def test_only_the_second_service_line_does_not_balance
    # Claim: 300.00 = 200.00 + (50.00 + 50.00). Line 1 balances
    # (200.00 = 150.00 + 50.00); line 2 is 100.00 - 40.00 - 50.00 = 10.00 short.
    result = plan(
      claim("9012", billed: d("300.00"), paid: d("200.00"),
                    services: [
                      service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]),
                      service("90785", d("100.00"), d("40.00"), [ adj("CO", "45", d("50.00")) ])
                    ])
    )

    unbalanced = assert_single_unbalanced_claim(result, "9012", :service_line_does_not_balance)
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

    unbalanced = assert_single_unbalanced_claim(result, "9005", :service_lines_do_not_sum_to_claim)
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

    unbalanced = assert_single_unbalanced_claim(result, "9006", :claim_does_not_balance)
    assert_equal d("5.00"), unbalanced.difference
  end

  def test_claim_off_by_a_tenth_of_a_cent_is_unbalanced
    # No tolerance and no rounding to cents: 0.001 is money the 835 does not explain.
    result = plan(
      claim("9007", billed: d("100.001"), paid: d("60.00"),
                    services: [ service("90837", d("100.001"), d("60.00"), [ adj("CO", "45", d("40.00")) ]) ])
    )

    unbalanced = assert_single_unbalanced_claim(result, "9007", :claim_does_not_balance)
    assert_instance_of BigDecimal, unbalanced.difference
    assert_equal d("0.001"), unbalanced.difference
    assert_empty result.entries
  end

  def test_service_line_off_by_a_hundredth_of_a_cent_is_unbalanced
    # Claim: 300.00 = 200.00 + (50.00 + 50.00). Line 1 is 0.0001 short and
    # line 2 is 0.0001 over.
    result = plan(
      claim("9008", billed: d("300.00"), paid: d("200.00"),
                    services: [
                      service("90837", d("200.00"), d("149.9999"), [ adj("CO", "45", d("50.00")) ]),
                      service("90785", d("100.00"), d("50.0001"), [ adj("CO", "45", d("50.00")) ])
                    ])
    )

    unbalanced = assert_single_unbalanced_claim(result, "9008", :service_line_does_not_balance)
    assert_instance_of BigDecimal, unbalanced.difference
    assert_equal d("0.0001"), unbalanced.difference
    assert_empty result.entries
  end

  def test_service_lines_off_from_the_claim_billed_amount_by_a_tenth_of_a_cent
    # Claim: 200.001 = 150.00 + PR-2 0.001 (claim level) + CO-45 50.00 (line).
    # The line balances on its own; 0.001 of the billed amount is not itemised.
    result = plan(
      claim("9009", billed: d("200.001"), paid: d("150.00"),
                    adjustments: [ adj("PR", "2", d("0.001")) ],
                    services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]) ])
    )

    unbalanced = assert_single_unbalanced_claim(result, "9009", :service_lines_do_not_sum_to_claim)
    assert_instance_of BigDecimal, unbalanced.difference
    assert_equal d("0.001"), unbalanced.difference
    assert_empty result.entries
  end

  def test_claim_off_by_a_thousandth_of_a_cent_is_unbalanced
    result = plan(
      claim("9010", billed: d("100.00001"), paid: d("60.00"),
                    services: [ service("90837", d("100.00001"), d("60.00"), [ adj("CO", "45", d("40.00")) ]) ])
    )

    unbalanced = assert_single_unbalanced_claim(result, "9010", :claim_does_not_balance)
    assert_instance_of BigDecimal, unbalanced.difference
    assert_equal d("0.00001"), unbalanced.difference
    assert_empty result.entries
  end

  def test_service_line_off_by_a_ten_thousandth_of_a_cent_is_unbalanced
    # Claim: 300.00 = 200.00 + (50.00 + 50.00). Line 1 is 0.000001 short and
    # line 2 is 0.000001 over, so the claim total and the line sum both hold.
    result = plan(
      claim("9011", billed: d("300.00"), paid: d("200.00"),
                    services: [
                      service("90837", d("200.00"), d("149.999999"), [ adj("CO", "45", d("50.00")) ]),
                      service("90785", d("100.00"), d("50.000001"), [ adj("CO", "45", d("50.00")) ])
                    ])
    )

    unbalanced = assert_single_unbalanced_claim(result, "9011", :service_line_does_not_balance)
    assert_instance_of BigDecimal, unbalanced.difference
    assert_equal d("0.000001"), unbalanced.difference
    assert_empty result.entries
  end

  # -- claims that cannot be identified or read ------------------------------

  def test_claim_without_a_usable_identifier_is_not_determinable
    [ nil, "", "  ", "\t\n", :"CLM-9001", 9001 ].each_with_index do |identifier, index|
      assert_claim_not_determinable("90#{index + 10}", "identifier #{identifier.inspect}:",
                                    **sound(identifier: identifier))
    end
  end

  def test_refused_claim_without_an_identifier_carries_nil_and_never_an_empty_string
    result = plan(claim("9020", **sound(identifier: nil)), balanced_claim)

    unbalanced = assert_single_unbalanced(result, "9020", :claim_not_determinable)
    assert_nil unbalanced.claim_identifier
    assert_equal "PAYER-CTL-9020", unbalanced.payer_control_number
    assert_nil unbalanced.difference
    assert_equal balanced_rows, rows(result.entries)
  end

  def test_claim_without_a_usable_payer_control_number_is_not_determinable
    # Without CLP07 a posted claim could not be told from its own correction.
    [ nil, "", "  ", "\t\n", :"PAYER-CTL-9030", 9030 ].each_with_index do |control, index|
      label = "payer control number #{control.inspect}:"
      identifier = "CLM-90#{index + 30}"
      result = plan(claim("unused", **sound(identifier: identifier, control: control)), balanced_claim)

      assert_equal [ [ identifier, control, :claim_not_determinable, nil ] ], refusals(result), label
      if control.nil?
        assert_nil result.unbalanced.first.payer_control_number, label
      else
        assert_equal control, result.unbalanced.first.payer_control_number, label
      end
      assert_empty result.entries.select { |entry| entry.claim_identifier == identifier }, label
      assert_equal balanced_rows, rows(result.entries), label
    end
  end

  def test_entries_carry_the_payer_control_number_exactly_as_sent
    control = " PAYER CTL-9040 "
    result = plan(claim("9040", **sound(control: control)))

    assert_empty result.unbalanced
    assert_equal 2, result.entries.length
    assert_equal [ control, control ], result.entries.map(&:payer_control_number)
    assert_equal [ "CLM-9040", "CLM-9040" ], result.entries.map(&:claim_identifier)
  end

  def test_status_code_that_is_not_a_plain_positive_integer_string_is_not_determinable
    # Never normalised: " 22" is neither a reversal nor an ordinary claim, and
    # a status is read whole, not line by line.
    statuses = [ nil, "", " ", " 22", "22 ", "022", "22\n", "abc\n22", "22\nabc", "0", "1.0", "-1", "A1", 22, 1,
                 :"22" ]

    statuses.each_with_index do |status, index|
      label = "status #{status.inspect}"
      assert_claim_not_determinable("91#{index + 10}", "#{label} on positive amounts:", **sound(status: status))
      assert_claim_not_determinable("92#{index + 10}", "#{label} on negated amounts:",
                                    **sound_reversal(status: status))
    end
  end

  # -- claim statuses that post ----------------------------------------------
  #
  # Only a money-bearing CLP02 posts: processed as primary, secondary or
  # tertiary (1, 2, 3), denied (4), processed and forwarded (19, 20, 21) and
  # reversal (22). Any other well-formed status is refused, never posted.

  def test_each_postable_non_reversal_status_posts_as_an_ordinary_claim
    assert_equal %w[1 2 3 4 19 20 21], NON_REVERSAL_POSTABLE_STATUSES

    NON_REVERSAL_POSTABLE_STATUSES.each_with_index do |status, index|
      number = "93#{index + 10}"
      result = plan(claim(number, **sound(status: status)))

      assert_empty result.unbalanced, "status #{status.inspect}"
      assert_equal balanced_rows(number), rows(result.entries), "status #{status.inspect}"
    end
  end

  def test_status_22_posts_and_is_the_only_reversal
    result = plan(claim("9320", **sound_reversal))

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9320", "PAYER-CTL-9320", :reversal, d("-150.00"), nil, nil, nil, nil ],
      [ "CLM-9320", "PAYER-CTL-9320", :reversal, d("-50.00"), "CO", "45", "90837", Date.new(2026, 9, 2) ]
    ], rows(result.entries)
  end

  def test_all_eight_postable_statuses_post_side_by_side_in_one_remittance
    claims = POSTABLE_STATUSES.each_with_index.map do |status, index|
      claim("93#{index + 30}", **(status == "22" ? sound_reversal : sound(status: status)))
    end
    result = plan(*claims)

    assert_empty result.unbalanced
    assert_equal 16, result.entries.length
    assert_equal claims.map(&:payer_control_number), result.entries.map(&:payer_control_number).uniq
    assert_equal [ "PAYER-CTL-9337" ],
                 result.entries.select { |entry| entry.kind == :reversal }.map(&:payer_control_number).uniq
  end

  def test_well_formed_status_that_carries_no_money_to_post_is_refused
    # 23 not our claim, 25 predetermination, and codes that are not in use.
    %w[23 25 5 99 10 18 24 220].each_with_index do |status, index|
      label = "status #{status.inspect}"
      assert_claim_status_not_postable("94#{index + 50}", "#{label} on positive amounts:", **sound(status: status))
      assert_claim_status_not_postable("94#{index + 70}", "#{label} on negated amounts:",
                                       **sound_reversal(status: status))
    end
  end

  def test_refused_status_reports_the_claim_and_carries_no_difference
    result = plan(balanced_claim("9341"), claim("9342", **sound(status: "23")), balanced_claim("9343"))

    assert_equal [ [ "CLM-9342", "PAYER-CTL-9342", :claim_status_not_postable, nil ] ], refusals(result)
    assert_equal balanced_rows("9341") + balanced_rows("9343"), rows(result.entries)
  end

  def test_claim_not_determinable_is_reported_before_claim_status_not_postable
    assert_claim_not_determinable("9351", "identifier nil:", **sound(status: "23", identifier: nil))
    assert_claim_not_determinable("9352", "adjustments nil:", **sound(status: "25", adjustments: nil))
    assert_claim_not_determinable(
      "9353", "reason code nil:", status: "23", billed: d("200.00"), paid: d("150.00"),
                                  adjustments: [ adj("PR", nil, d("50.00")) ]
    )
  end

  def test_claim_status_not_postable_is_reported_before_every_later_reason
    line = ->(billed, paid, cas) { [ service("90837", d(billed), d(paid), [ adj("CO", "45", d(cas)) ]) ] }

    assert_claim_status_not_postable("9361", "before amount_not_determinable:", **sound(status: "23", paid: nil))
    assert_claim_status_not_postable("9362", "before amount_not_determinable (Float):",
                                     **sound(status: "25", billed: 200.0))
    assert_claim_status_not_postable("9363", "before negative_amount_not_reversal:",
                                     **sound_reversal(status: "23"))
    assert_claim_status_not_postable("9364", "before claim_does_not_balance:",
                                     **sound(status: "23", billed: d("999.00")))
    assert_claim_status_not_postable(
      "9365", "before service_line_does_not_balance:", status: "5", billed: d("300.00"), paid: d("200.00"),
                                                       services: line.call("200.00", "150.00", "40.00") +
                                                                 line.call("100.00", "50.00", "60.00")
    )
    assert_claim_status_not_postable(
      "9366", "before service_lines_do_not_sum_to_claim:",
      status: "99", billed: d("250.00"), paid: d("150.00"), adjustments: [ adj("PR", "2", d("50.00")) ],
      services: line.call("200.00", "150.00", "50.00")
    )
  end

  # -- claims that must be uniquely identifiable ------------------------------
  #
  # A posted claim is keyed by (claim identifier, payer control number). When
  # two or more claims of one remittance share that pair, none of them can be
  # told from the others, so every one of them is refused.

  def test_two_claims_sharing_identifier_and_payer_control_number_are_both_refused
    result = plan(balanced_claim("9501"), balanced_claim("9502"), balanced_claim("9501"))

    assert_equal [
      [ "CLM-9501", "PAYER-CTL-9501", :claim_not_unique, nil ],
      [ "CLM-9501", "PAYER-CTL-9501", :claim_not_unique, nil ]
    ], refusals(result)
    assert_not_posted result, "9501"
    assert_equal balanced_rows("9502"), rows(result.entries)
  end

  def test_every_claim_sharing_a_key_is_refused_however_many_there_are
    # The copies need not agree on anything but the key.
    result = plan(
      balanced_claim("9511"),
      claim("9511", billed: d("80.00"), paid: d("80.00")),
      balanced_claim("9512"),
      claim("9511", **sound_reversal),
      balanced_claim("9513"),
      balanced_claim("9513")
    )

    assert_equal [
      [ "CLM-9511", "PAYER-CTL-9511", :claim_not_unique, nil ],
      [ "CLM-9511", "PAYER-CTL-9511", :claim_not_unique, nil ],
      [ "CLM-9511", "PAYER-CTL-9511", :claim_not_unique, nil ],
      [ "CLM-9513", "PAYER-CTL-9513", :claim_not_unique, nil ],
      [ "CLM-9513", "PAYER-CTL-9513", :claim_not_unique, nil ]
    ], refusals(result)
    assert_equal balanced_rows("9512"), rows(result.entries)
  end

  def test_remittance_of_nothing_but_duplicates_posts_nothing
    result = plan(balanced_claim("9521"), balanced_claim("9521"))

    assert_equal [ :claim_not_unique, :claim_not_unique ], result.unbalanced.map(&:reason)
    assert_equal [ nil, nil ], result.unbalanced.map(&:difference)
    assert_empty result.entries
  end

  def test_claims_sharing_only_the_identifier_or_only_the_payer_control_number_both_post
    date = Date.new(2026, 9, 2)
    # A reversal and its correction: one CLP01, two CLP07.
    same_identifier = plan(
      claim("9531", **sound_reversal),
      claim("9532", **sound(identifier: "CLM-9531"))
    )
    same_control = plan(
      claim("9533", **sound),
      claim("9534", **sound(control: "PAYER-CTL-9533"))
    )

    assert_empty same_identifier.unbalanced
    assert_equal [
      [ "CLM-9531", "PAYER-CTL-9531", :reversal, d("-150.00"), nil, nil, nil, nil ],
      [ "CLM-9531", "PAYER-CTL-9531", :reversal, d("-50.00"), "CO", "45", "90837", date ],
      [ "CLM-9531", "PAYER-CTL-9532", :payer_payment, d("150.00"), nil, nil, nil, nil ],
      [ "CLM-9531", "PAYER-CTL-9532", :contractual_adjustment, d("50.00"), "CO", "45", "90837", date ]
    ], rows(same_identifier.entries)
    assert_empty same_control.unbalanced
    assert_equal [
      [ "CLM-9533", "PAYER-CTL-9533", :payer_payment, d("150.00"), nil, nil, nil, nil ],
      [ "CLM-9533", "PAYER-CTL-9533", :contractual_adjustment, d("50.00"), "CO", "45", "90837", date ],
      [ "CLM-9534", "PAYER-CTL-9533", :payer_payment, d("150.00"), nil, nil, nil, nil ],
      [ "CLM-9534", "PAYER-CTL-9533", :contractual_adjustment, d("50.00"), "CO", "45", "90837", date ]
    ], rows(same_control.entries)
  end

  def test_swapped_identifier_and_payer_control_number_are_two_different_keys
    # The key is the ordered pair, not the two values in any order or joined.
    result = plan(
      claim("9541", **sound(identifier: "AB", control: "C")),
      claim("9542", **sound(identifier: "A", control: "BC")),
      claim("9543", **sound(identifier: "C", control: "AB"))
    )

    assert_empty result.unbalanced
    assert_equal [ %w[AB C], %w[A BC], %w[C AB] ],
                 result.entries.map { |entry| [ entry.claim_identifier, entry.payer_control_number ] }.uniq
  end

  def test_uniqueness_only_counts_claims_that_are_determinable
    # The unreadable copies are refused for what is wrong with them and do not
    # make the readable claim's key ambiguous: it is not :claim_not_unique. It
    # is still held back, because it shares their claim identifier.
    result = plan(
      claim("9551", **sound(status: " 22")),
      balanced_claim("9551"),
      claim("9551", **sound(adjustments: nil)),
      balanced_claim("9552")
    )

    assert_equal [
      [ "CLM-9551", "PAYER-CTL-9551", :claim_not_determinable, nil ],
      [ "CLM-9551", "PAYER-CTL-9551", :related_claim_refused, nil ],
      [ "CLM-9551", "PAYER-CTL-9551", :claim_not_determinable, nil ]
    ], refusals(result)
    assert_equal balanced_rows("9552"), rows(result.entries)
  end

  def test_claim_not_determinable_is_reported_before_claim_not_unique
    result = plan(
      claim("9561", **sound(status: "022")),
      claim("9561", **sound(status: "")),
      balanced_claim("9562"),
      balanced_claim("9562")
    )

    assert_equal [
      [ "CLM-9561", "PAYER-CTL-9561", :claim_not_determinable, nil ],
      [ "CLM-9561", "PAYER-CTL-9561", :claim_not_determinable, nil ],
      [ "CLM-9562", "PAYER-CTL-9562", :claim_not_unique, nil ],
      [ "CLM-9562", "PAYER-CTL-9562", :claim_not_unique, nil ]
    ], refusals(result)
    assert_empty result.entries
  end

  def test_claim_not_unique_is_reported_before_claim_status_not_postable
    # A claim with a status that does not post still makes its key ambiguous.
    result = plan(
      claim("9571", **sound(status: "23")),
      balanced_claim("9571"),
      claim("9572", **sound(status: "25")),
      claim("9572", **sound(status: "25")),
      balanced_claim("9573")
    )

    assert_equal [
      [ "CLM-9571", "PAYER-CTL-9571", :claim_not_unique, nil ],
      [ "CLM-9571", "PAYER-CTL-9571", :claim_not_unique, nil ],
      [ "CLM-9572", "PAYER-CTL-9572", :claim_not_unique, nil ],
      [ "CLM-9572", "PAYER-CTL-9572", :claim_not_unique, nil ]
    ], refusals(result)
    assert_equal balanced_rows("9573"), rows(result.entries)
  end

  def test_claim_not_unique_is_reported_before_every_later_reason
    # Each copy would also fail a later check; the duplicate key is reported,
    # with no difference.
    result = plan(
      claim("9581", **sound(paid: nil)),
      claim("9581", **sound(billed: d("999.00"))),
      claim("9581", **sound(paid: d("-150.00"))),
      claim("9581", status: "22", billed: d("200.00"), paid: d("200.00")),
      balanced_claim("9582")
    )

    assert_equal [ [ "CLM-9581", "PAYER-CTL-9581", :claim_not_unique, nil ] ] * 4, refusals(result)
    assert_equal balanced_rows("9582"), rows(result.entries)
  end

  # -- a refusal holds every claim that shares its claim identifier -----------
  #
  # Two CLP loops with one CLP01 belong together (a reversal and its
  # correction). Posting one while the other is refused would leave half of
  # the pair in the ledger, so a claim that would post is refused as
  # :related_claim_refused when any refused claim of the remittance has the
  # same claim identifier. Only an identifier that is a present String, and
  # only exact equality, relates two claims.

  def test_claim_that_would_post_is_held_when_its_twin_with_a_malformed_status_is_refused
    # Same CLP01 and CLP07; 100.00 = 60.00 + CO-45 40.00. Only the status differs.
    twin = lambda do |status|
      claim("9801", status: status, billed: d("100.00"), paid: d("60.00"),
                    services: [ service("90837", d("100.00"), d("60.00"), [ adj("CO", "45", d("40.00")) ]) ])
    end
    result = plan(twin.call("1"), twin.call("01"))

    assert_equal [
      [ "CLM-9801", "PAYER-CTL-9801", :related_claim_refused, nil ],
      [ "CLM-9801", "PAYER-CTL-9801", :claim_not_determinable, nil ]
    ], refusals(result)
    assert_empty result.entries
  end

  def test_correction_read_from_an_835_is_held_when_its_reversal_has_no_payer_control_number
    intact = "CLP*CLM-1011*22*-200.00*-90.00*-60.00*12*PAYER-CTL-1011*11~"
    blanked = "CLP*CLM-1011*22*-200.00*-90.00*-60.00*12**11~"
    text = File.read(File.join(FIXTURES, "reversal_clp22.835"))

    assert_includes text, intact
    remittance = Corvid::Rcm::Edi835Reader.new(text.sub(intact, blanked)).parse
    result = Corvid::Rcm::PostingPlan.from(remittance)

    assert_equal %w[22 1], remittance.claims.map(&:status_code)
    assert_equal %i[claim_not_determinable related_claim_refused], result.unbalanced.map(&:reason)
    assert_equal %w[CLM-1011 CLM-1011], result.unbalanced.map(&:claim_identifier)
    assert_equal "PAYER-CTL-1012", result.unbalanced.last.payer_control_number
    assert_equal [ nil, nil ], result.unbalanced.map(&:difference)
    assert_empty result.entries
  end

  def test_reversal_with_a_positive_adjustment_holds_its_correction
    # The reversal balances (-200.00 = -250.00 + 50.00) but one sign is not flipped.
    result = plan(
      claim("9811", status: "22", billed: d("-200.00"), paid: d("-250.00"),
                    services: [ service("90837", d("-200.00"), d("-250.00"), [ adj("CO", "45", d("50.00")) ]) ]),
      claim("9812", **sound(identifier: "CLM-9811"))
    )

    assert_equal [
      [ "CLM-9811", "PAYER-CTL-9811", :reversal_sign_ambiguous, nil ],
      [ "CLM-9811", "PAYER-CTL-9812", :related_claim_refused, nil ]
    ], refusals(result)
    assert_empty result.entries
  end

  def test_unrelated_claim_still_posts_and_refusals_stay_in_claim_order
    # The related claims sit before and after the refused one; each claim is
    # reported once, and the refused claim keeps its own reason and difference.
    result = plan(
      claim("9821", **sound(identifier: "CLM-9822")),
      balanced_claim("9820"),
      claim("9822", **sound(billed: d("200.01"))),
      claim("9823", **sound(identifier: "CLM-9822")),
      balanced_claim("9824")
    )

    assert_equal [
      [ "CLM-9822", "PAYER-CTL-9821", :related_claim_refused, nil ],
      [ "CLM-9822", "PAYER-CTL-9822", :claim_does_not_balance, d("0.01") ],
      [ "CLM-9822", "PAYER-CTL-9823", :related_claim_refused, nil ]
    ], refusals(result)
    assert_equal balanced_rows("9820") + balanced_rows("9824"), rows(result.entries)
  end

  def test_claim_identifiers_relate_only_by_exact_string_equality
    # No trimming, no case folding, no prefix match.
    result = plan(
      claim("9831", **sound(status: "23")),
      claim("9832", **sound(identifier: "CLM-9831 ")),
      claim("9833", **sound(identifier: "clm-9831")),
      claim("9834", **sound(identifier: "CLM-98310"))
    )

    assert_equal [ [ "CLM-9831", "PAYER-CTL-9831", :claim_status_not_postable, nil ] ], refusals(result)
    assert_equal %w[PAYER-CTL-9832 PAYER-CTL-9833 PAYER-CTL-9834], result.entries.map(&:payer_control_number).uniq
    assert_equal 6, result.entries.length
  end

  def test_refused_claim_without_a_string_identifier_holds_nothing
    # nil is not "", and :"CLM-9099" is not "CLM-9099": the sound claim, with
    # its own identifier, is still posted.
    [ nil, "", " ", :"CLM-9099" ].each_with_index do |identifier, index|
      label = "identifier #{identifier.inspect}:"
      result = plan(claim("984#{index}", **sound(identifier: identifier)), balanced_claim)

      assert_equal [ [ identifier, "PAYER-CTL-984#{index}", :claim_not_determinable, nil ] ], refusals(result), label
      assert_equal balanced_rows, rows(result.entries), label
    end
  end

  def test_claim_whose_services_are_not_an_array_of_services_is_not_determinable
    paid_in_full = { billed: d("200.00"), paid: d("200.00") }
    line = service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ])
    lookalike = LookalikeService.new("90837", d("200.00"), d("150.00"), Date.new(2026, 9, 2),
                                     [ adj("CO", "45", d("50.00")) ])

    assert_claim_not_determinable("9401", "services nil:", **paid_in_full, services: nil)
    assert_claim_not_determinable("9402", "services as an empty Hash:", **paid_in_full, services: {})
    assert_claim_not_determinable("9403", "services as a Hash:", **sound(services: { "90837" => line }))
    assert_claim_not_determinable("9404", "nil among the services:", **sound(services: [ line, nil ]))
    assert_claim_not_determinable("9405", "an adjustment among the services:",
                                  **sound(services: [ line, adj("CO", "45", d("0.00")) ]))
    assert_claim_not_determinable("9406", "a lookalike service:", **sound(services: [ lookalike ]))
    assert_claim_not_determinable("9407", "services as an Array subclass:",
                                  **sound(services: ArraySubclass.new([ line ])))
    assert_claim_not_determinable("9408", "services as an empty Array subclass:",
                                  **paid_in_full, services: ArraySubclass.new)
  end

  def test_claim_whose_adjustments_are_not_an_array_of_adjustments_is_not_determinable
    lookalike = LookalikeAdjustment.new("PR", "2", d("0.00"), nil)

    assert_claim_not_determinable("9411", "adjustments nil:", **sound(adjustments: nil))
    assert_claim_not_determinable("9412", "adjustments as an empty Hash:", **sound(adjustments: {}))
    assert_claim_not_determinable("9413", "adjustments as a Hash:",
                                  **sound(adjustments: { "PR-2" => adj("PR", "2", d("0.00")) }))
    assert_claim_not_determinable("9414", "nil among the adjustments:", **sound(adjustments: [ nil ]))
    assert_claim_not_determinable("9415", "a lookalike adjustment:", **sound(adjustments: [ lookalike ]))
    assert_claim_not_determinable("9416", "a service among the adjustments:",
                                  **sound(adjustments: [ service("90837", d("0.00"), d("0.00")) ]))
    assert_claim_not_determinable("9417", "adjustments as an Array subclass:",
                                  **sound(adjustments: ArraySubclass.new([ adj("PR", "2", d("0.00")) ])))
    assert_claim_not_determinable("9418", "adjustments as an empty Array subclass:",
                                  **sound(adjustments: ArraySubclass.new))
  end

  def test_service_whose_adjustments_are_not_an_array_of_adjustments_is_not_determinable
    paid_in_full = { billed: d("200.00"), paid: d("200.00") }
    full_line = ->(adjustments) { [ service("90837", d("200.00"), d("200.00"), adjustments) ] }
    line = ->(adjustments) { [ service("90837", d("200.00"), d("150.00"), adjustments) ] }
    co45 = adj("CO", "45", d("50.00"))

    assert_claim_not_determinable("9421", "service adjustments nil:", **paid_in_full, services: full_line.call(nil))
    assert_claim_not_determinable("9422", "service adjustments as an empty Hash:",
                                  **paid_in_full, services: full_line.call({}))
    assert_claim_not_determinable("9423", "service adjustments as a Hash:",
                                  **sound(services: line.call({ "CO-45" => co45 })))
    assert_claim_not_determinable("9424", "nil among a service's adjustments:",
                                  **sound(services: line.call([ co45, nil ])))
    assert_claim_not_determinable("9425", "a lookalike among a service's adjustments:",
                                  **sound(services: line.call([ LookalikeAdjustment.new("CO", "45", d("50.00"), nil) ])))
    assert_claim_not_determinable("9427", "a service's adjustments as an Array subclass:",
                                  **sound(services: line.call(ArraySubclass.new([ co45 ]))))
    assert_claim_not_determinable("9428", "a service's adjustments as an empty Array subclass:",
                                  **paid_in_full, services: full_line.call(ArraySubclass.new))
    # Only the second line is broken.
    assert_claim_not_determinable(
      "9426", "second service's adjustments nil:",
      billed: d("300.00"), paid: d("250.00"),
      services: [ service("90837", d("200.00"), d("150.00"), [ co45 ]), service("90785", d("100.00"), d("100.00"), nil) ]
    )
  end

  def test_adjustment_without_a_reason_code_is_not_determinable
    # A CAS without a CARC is a broken segment, and refusing it keeps the
    # payment entry the only entry with a nil reason code.
    [ nil, "", "  ", "\n", :"45", 45 ].each_with_index do |reason_code, index|
      label = "reason code #{reason_code.inspect}"
      on_line = [ service("90837", d("200.00"), d("150.00"), [ adj("CO", reason_code, d("50.00")) ]) ]
      assert_claim_not_determinable("95#{index + 10}", "#{label} on a service line:", **sound(services: on_line))
      assert_claim_not_determinable("96#{index + 10}", "#{label} at claim level:",
                                    billed: d("200.00"), paid: d("150.00"),
                                    adjustments: [ adj("PR", reason_code, d("50.00")) ])
    end
  end

  def test_adjustment_reason_code_that_is_a_string_subclass_is_not_determinable
    reason_code = StringSubclass.new("45")
    on_line = [ service("90837", d("200.00"), d("150.00"), [ adj("CO", reason_code, d("50.00")) ]) ]

    assert_equal "45", reason_code
    assert_claim_not_determinable("9601", "on a service line:", **sound(services: on_line))
    assert_claim_not_determinable("9602", "at claim level:", billed: d("200.00"), paid: d("150.00"),
                                                             adjustments: [ adj("PR", reason_code, d("50.00")) ])
  end

  def test_adjustment_reason_code_is_checked_on_every_adjustment_not_only_the_first
    line = service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("30.00")), adj("PR", nil, d("20.00")) ])

    assert_claim_not_determinable("9701", **sound(services: [ line ]))
    assert_claim_not_determinable(
      "9702", billed: d("300.00"), paid: d("200.00"),
              services: [
                service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]),
                service("90785", d("100.00"), d("50.00"), [ adj("CO", "", d("50.00")) ])
              ]
    )
  end

  def test_claim_not_determinable_is_reported_before_any_other_reason
    # Each claim here would also fail a later check.
    assert_claim_not_determinable("9711", "before amount_not_determinable:", **sound(identifier: nil, paid: nil))
    assert_claim_not_determinable("9712", "before amount_not_determinable (status):",
                                  **sound(status: " 22", billed: 200))
    assert_claim_not_determinable(
      "9713", "before amount_not_determinable (reason code):",
      billed: d("200.00"), paid: d("150.00"),
      services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", nil, 50.0) ]) ]
    )
    assert_claim_not_determinable(
      "9714", "before reversal_sign_ambiguous:", status: "22", billed: d("200.00"), paid: d("150.00"),
                                                 services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "", d("50.00")) ]) ]
    )
    assert_claim_not_determinable("9715", "before claim_does_not_balance:",
                                  **sound(identifier: "  ", billed: d("999.00")))
  end

  # -- strings that cannot be read -------------------------------------------
  #
  # A String whose bytes are not valid in its encoding is refused like any
  # other unreadable field. It never raises out of `from`, where the
  # ArgumentError would read as a malformed remittance and post nothing.

  def test_claim_identifier_with_invalid_encoding_is_not_determinable
    assert_claim_not_determinable("9721", **sound(identifier: unreadable("CLM-")))
  end

  def test_payer_control_number_with_invalid_encoding_is_not_determinable
    control = unreadable("PAYER-CTL-")
    result = plan(claim("9722", **sound(control: control)), balanced_claim)

    assert_equal [ :claim_not_determinable ], result.unbalanced.map(&:reason)
    assert_equal [ "CLM-9722" ], result.unbalanced.map(&:claim_identifier)
    assert_equal [ nil ], result.unbalanced.map(&:difference)
    assert_equal balanced_rows, rows(result.entries)
  end

  def test_status_code_with_invalid_encoding_is_not_determinable
    assert_claim_not_determinable("9723", "status 1 + invalid byte:", **sound(status: unreadable("1")))
    assert_claim_not_determinable("9724", "status 22 + invalid byte:", **sound_reversal(status: unreadable("22")))
    assert_claim_not_determinable("9725", "status of one invalid byte:", **sound(status: unreadable("")))
  end

  def test_reason_code_with_invalid_encoding_is_not_determinable
    on_line = [ service("90837", d("200.00"), d("150.00"), [ adj("CO", unreadable("45"), d("50.00")) ]) ]

    assert_claim_not_determinable("9726", "on a service line:", **sound(services: on_line))
    assert_claim_not_determinable("9727", "at claim level:", billed: d("200.00"), paid: d("150.00"),
                                                             adjustments: [ adj("PR", unreadable("2"), d("50.00")) ])
    # Only the second adjustment of the second line is unreadable.
    assert_claim_not_determinable(
      "9728", "on the last adjustment of the last line:", billed: d("300.00"), paid: d("200.00"),
                                                          services: [
                                                            service("90837", d("200.00"), d("150.00"),
                                                                    [ adj("CO", "45", d("50.00")) ]),
                                                            service("90785", d("100.00"), d("50.00"),
                                                                    [ adj("CO", "45", d("30.00")),
                                                                      adj("PR", unreadable("1"), d("20.00")) ])
                                                          ]
    )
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

  def test_float_adjustment_amount_on_the_second_service_line_is_not_determinable
    # Line 1 is sound; with the Float read as 50.00 the claim would balance.
    assert_amount_not_determinable(
      "9021", billed: d("300.00"), paid: d("200.00"),
              services: [
                service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]),
                service("90785", d("100.00"), d("50.00"), [ adj("CO", "45", 50.0) ])
              ]
    )
  end

  def test_float_billed_or_paid_amount_on_the_second_service_line_is_not_determinable
    first = service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ])
    co45 = [ adj("CO", "45", d("50.00")) ]

    assert_amount_not_determinable("9022", billed: d("300.00"), paid: d("200.00"),
                                           services: [ first, service("90785", 100.0, d("50.00"), co45) ])
    assert_amount_not_determinable("9023", billed: d("300.00"), paid: d("200.00"),
                                           services: [ first, service("90785", d("100.00"), 50.0, co45) ])
  end

  def test_reversal_with_an_undeterminable_amount_is_not_determinable
    assert_amount_not_determinable(
      "9010", status: "22", billed: d("-200.00"), paid: nil,
              services: [ service("90837", d("-200.00"), d("0.00"), [ adj("CO", "45", d("-200.00")) ]) ]
    )
  end

  # -- reversals -------------------------------------------------------------
  #
  # A CLP02 = 22 reversal arrives with its amounts already negated by the payer
  # (X12 005010X221A1). They are posted as they are, never negated again.

  def test_hand_built_reversal_posts_negative_claim_level_and_service_level_amounts_as_sent
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9001", status: "22", billed: d("-200.00"), paid: d("-120.00"),
                    adjustments: [ adj("PR", "2", d("-10.00")) ],
                    services: [
                      service("90837", d("-200.00"), d("-130.00"),
                              [ adj("CO", "45", d("-50.00")), adj("ZZ", "999", d("-20.00")) ])
                    ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9001", "PAYER-CTL-9001", :reversal, d("-120.00"), nil, nil, nil, nil ],
      [ "CLM-9001", "PAYER-CTL-9001", :reversal, d("-10.00"), "PR", "2", nil, nil ],
      [ "CLM-9001", "PAYER-CTL-9001", :reversal, d("-50.00"), "CO", "45", "90837", date ],
      [ "CLM-9001", "PAYER-CTL-9001", :reversal, d("-20.00"), "ZZ", "999", "90837", date ]
    ], rows(result.entries)
    assert_equal d("-200.00"), result.entries.sum(BigDecimal("0"), &:amount)
  end

  def test_reversal_entries_are_the_negation_of_the_original_posting
    original = plan(claim("9002", **sound))
    reversal = plan(claim("9002", **sound_reversal))

    assert_empty reversal.unbalanced
    assert_equal original.entries.map { |entry| -entry.amount }, reversal.entries.map(&:amount)
    assert_equal [ :reversal ], reversal.entries.map(&:kind).uniq
    strip = ->(entries) { rows(entries).map { |row| row[0, 2] + row[4..] } }
    assert_equal strip.call(original.entries), strip.call(reversal.entries)
    assert_equal BigDecimal("0"), (original.entries + reversal.entries).sum(BigDecimal("0"), &:amount)
  end

  def test_reversal_of_a_denial_posts_a_zero_reversal_payment
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9003", status: "22", billed: d("-200.00"), paid: d("0.00"),
                    services: [ service("90837", d("-200.00"), d("0.00"), [ adj("CO", "50", d("-200.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9003", "PAYER-CTL-9003", :reversal, d("0"), nil, nil, nil, nil ],
      [ "CLM-9003", "PAYER-CTL-9003", :reversal, d("-200.00"), "CO", "50", "90837", date ]
    ], rows(result.entries)
    payment = result.entries.first
    assert_predicate payment.amount, :zero?
    assert_equal BigDecimal::SIGN_POSITIVE_ZERO, payment.amount.sign
  end

  def test_reversal_whose_paid_amount_is_negative_zero_posts_a_zero_payment
    # The payer's value is carried as sent, so the sign of the zero is not
    # asserted; it is neither a positive amount nor money.
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9012", status: "22", billed: d("-200.00"), paid: d("-0"),
                    services: [ service("90837", d("-200.00"), d("-0"), [ adj("CO", "50", d("-200.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9012", "PAYER-CTL-9012", :reversal, d("0"), nil, nil, nil, nil ],
      [ "CLM-9012", "PAYER-CTL-9012", :reversal, d("-200.00"), "CO", "50", "90837", date ]
    ], rows(result.entries)
    payment = result.entries.first
    assert_instance_of BigDecimal, payment.amount
    assert_equal 0, payment.amount
    assert_predicate payment.amount, :zero?
    assert_equal d("-200.00"), result.entries.sum(BigDecimal("0"), &:amount)
  end

  def test_reversal_balance_rule_applies_to_the_signed_amounts
    # -200.00 = -90.00 + -109.99 leaves -0.01 unexplained.
    result = plan(
      claim("9004", status: "22", billed: d("-200.00"), paid: d("-90.00"),
                    services: [ service("90837", d("-200.00"), d("-90.00"), [ adj("CO", "45", d("-109.99")) ]) ])
    )

    unbalanced = assert_single_unbalanced_claim(result, "9004", :claim_does_not_balance)
    assert_equal d("-0.01"), unbalanced.difference
    assert_empty result.entries
  end

  def test_reversal_with_positive_amounts_is_not_posted
    # Not the shape a conformant payer sends: the plan refuses to guess
    # whether these are the original amounts or a correction mislabelled 22.
    assert_reversal_sign_ambiguous(
      "9005", billed: d("200.00"), paid: d("90.00"),
              services: [ service("90837", d("200.00"), d("90.00"), [ adj("CO", "45", d("110.00")) ]) ]
    )
  end

  def test_reversal_with_only_a_positive_service_adjustment_is_not_posted
    # Balances (-200.00 = -250.00 + 50.00) but one sign is not flipped.
    assert_reversal_sign_ambiguous(
      "9006", billed: d("-200.00"), paid: d("-250.00"),
              services: [ service("90837", d("-200.00"), d("-250.00"), [ adj("CO", "45", d("50.00")) ]) ]
    )
  end

  def test_reversal_with_only_a_positive_claim_level_adjustment_is_not_posted
    # Balances (-200.00 = -250.00 + 50.00; the line is -200.00 = -200.00).
    assert_reversal_sign_ambiguous(
      "9007", billed: d("-200.00"), paid: d("-250.00"),
              adjustments: [ adj("PR", "2", d("50.00")) ],
              services: [ service("90837", d("-200.00"), d("-200.00")) ]
    )
  end

  def test_reversal_with_only_a_positive_claim_paid_amount_is_not_posted
    # Balances (-200.00 = 10.00 + -210.00).
    assert_reversal_sign_ambiguous(
      "9008", billed: d("-200.00"), paid: d("10.00"), adjustments: [ adj("CO", "45", d("-210.00")) ]
    )
  end

  def test_reversal_with_only_a_positive_service_paid_amount_is_not_posted
    # Balances: claim -200.00 = -50.00 + -150.00; line 1 -100.00 = 50.00 +
    # -150.00; line 2 -100.00 = -100.00; lines sum to -200.00.
    assert_reversal_sign_ambiguous(
      "9009", billed: d("-200.00"), paid: d("-50.00"),
              services: [
                service("90837", d("-100.00"), d("50.00"), [ adj("CO", "45", d("-150.00")) ]),
                service("90785", d("-100.00"), d("-100.00"))
              ]
    )
  end

  def test_reversal_with_a_positive_billed_amount_is_ambiguous_rather_than_unbalanced
    # A positive billed amount cannot balance against amounts that are all
    # <= 0, but the sign is what is wrong with it and what is reported.
    assert_reversal_sign_ambiguous(
      "9010", billed: d("200.00"), paid: d("-90.00"),
              services: [ service("90837", d("-200.00"), d("-90.00"), [ adj("CO", "45", d("-110.00")) ]) ]
    )
    assert_reversal_sign_ambiguous(
      "9011", billed: d("-200.00"), paid: d("-90.00"),
              services: [ service("90837", d("200.00"), d("-90.00"), [ adj("CO", "45", d("-110.00")) ]) ]
    )
  end

  def test_reversal_with_one_positive_amount_of_a_tenth_of_a_cent_is_not_posted
    # Balances: claim -200.00 = -150.001 + PR-2 0.001 + CO-45 -50.00; the line
    # is -200.00 = -150.00 + -50.00. Only the 0.001 is above zero.
    assert_reversal_sign_ambiguous(
      "9013", billed: d("-200.00"), paid: d("-150.001"),
              adjustments: [ adj("PR", "2", d("0.001")) ],
              services: [ service("90837", d("-200.00"), d("-150.00"), [ adj("CO", "45", d("-50.00")) ]) ]
    )
  end

  # -- negative amounts outside a reversal -----------------------------------
  #
  # A take-back arrives as a CLP02 = 22 reversal. A claim with any other status
  # must not carry a negative billed or paid amount, on the claim or on a
  # service line; it is refused, never posted as sent and never treated as a
  # reversal. A negative CAS amount is legitimate and is posted as sent.

  def test_non_reversal_claim_with_negative_billed_and_paid_is_refused
    # Balances (-50.00 = -50.00) and would be a clean reversal under status 22.
    assert_negative_amount_not_reversal(
      "9001", billed: d("-50.00"), paid: d("-50.00"), services: [ service("90837", d("-50.00"), d("-50.00")) ]
    )
  end

  def test_non_reversal_claim_with_only_a_negative_claim_billed_amount_is_refused
    # Balances (-50.00 = 0.00 + -50.00), so the sign is the only thing wrong.
    assert_negative_amount_not_reversal(
      "9011", billed: d("-50.00"), paid: d("0.00"), adjustments: [ adj("CO", "45", d("-50.00")) ]
    )
  end

  def test_non_reversal_claim_with_only_a_negative_claim_paid_amount_is_refused
    # Balances (100.00 = -20.00 + 120.00).
    assert_negative_amount_not_reversal(
      "9012", billed: d("100.00"), paid: d("-20.00"), adjustments: [ adj("CO", "45", d("120.00")) ]
    )
  end

  def test_non_reversal_claim_with_only_a_negative_line_paid_amount_is_refused
    # Balances: claim 200.00 = 50.00 + 150.00; line 1 100.00 = -50.00 + 150.00;
    # line 2 100.00 = 100.00; lines sum to 200.00.
    assert_negative_amount_not_reversal(
      "9013", billed: d("200.00"), paid: d("50.00"),
              services: [
                service("90837", d("100.00"), d("-50.00"), [ adj("CO", "45", d("150.00")) ]),
                service("90785", d("100.00"), d("100.00"))
              ]
    )
  end

  def test_non_reversal_claim_with_only_a_negative_line_billed_amount_is_refused
    # Balances: claim 100.00 = 150.00 + -50.00; line 1 150.00 = 150.00;
    # line 2 -50.00 = 0.00 + -50.00; lines sum to 100.00.
    assert_negative_amount_not_reversal(
      "9014", billed: d("100.00"), paid: d("150.00"),
              services: [
                service("90837", d("150.00"), d("150.00")),
                service("90785", d("-50.00"), d("0.00"), [ adj("CO", "45", d("-50.00")) ])
              ]
    )
  end

  def test_non_reversal_claim_with_a_paid_amount_a_tenth_of_a_cent_below_zero_is_refused
    # Balances (200.00 = -0.001 + 200.001).
    assert_negative_amount_not_reversal(
      "9019", billed: d("200.00"), paid: d("-0.001"), adjustments: [ adj("CO", "45", d("200.001")) ]
    )
  end

  def test_negative_amount_is_refused_under_every_status_but_22
    NON_REVERSAL_POSTABLE_STATUSES.each_with_index do |status, index|
      assert_negative_amount_not_reversal("98#{index + 10}", "status #{status.inspect}:",
                                          **sound_reversal(status: status))
    end
  end

  def test_negative_amount_is_reported_before_any_balance_reason
    # Status "1" with a negative paid amount that also fails the claim balance
    # (200.00 - -150.00 - 50.00 = 300.00): the sign is reported, with no difference.
    assert_negative_amount_not_reversal("9015", "before claim_does_not_balance:", **sound(paid: d("-150.00")))
    # Fails the line balance and the line sum as well.
    assert_negative_amount_not_reversal(
      "9016", "before the service line reasons:",
      billed: d("250.00"), paid: d("150.00"), adjustments: [ adj("PR", "2", d("100.00")) ],
      services: [ service("90837", d("200.00"), d("-150.00"), [ adj("CO", "45", d("50.00")) ]) ]
    )
  end

  def test_amount_not_determinable_is_reported_before_a_negative_amount
    assert_amount_not_determinable("9017", **sound(billed: nil, paid: d("-150.00")))
  end

  def test_status_4_denial_with_zero_paid_and_zero_billed_line_still_posts
    # Zero is not negative: a denial pays 0.00 and may carry a 0.00 line.
    date = Date.new(2026, 9, 2)
    result = plan(
      claim("9018", status: "4", billed: d("200.00"), paid: d("0.00"),
                    services: [
                      service("90837", d("200.00"), d("0.00"), [ adj("CO", "50", d("200.00")) ]),
                      service("90785", d("0.00"), d("0.00"))
                    ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9018", "PAYER-CTL-9018", :payer_payment, d("0"), nil, nil, nil, nil ],
      [ "CLM-9018", "PAYER-CTL-9018", :contractual_adjustment, d("200.00"), "CO", "50", "90837", date ]
    ], rows(result.entries)
  end

  def test_non_reversal_line_with_a_negative_adjustment_posts_it_as_sent
    # 100.00 = 120.00 + -20.00.
    result = plan(
      claim("9002", billed: d("100.00"), paid: d("120.00"),
                    services: [ service("90837", d("100.00"), d("120.00"), [ adj("CO", "45", d("-20.00")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9002", "PAYER-CTL-9002", :payer_payment, d("120.00"), nil, nil, nil, nil ],
      [ "CLM-9002", "PAYER-CTL-9002", :contractual_adjustment, d("-20.00"), "CO", "45", "90837",
        Date.new(2026, 9, 2) ]
    ], rows(result.entries)
  end

  def test_line_that_would_balance_only_on_absolute_values_is_unbalanced
    # |100.00 - 120.00| = 20.00, but 100.00 - 120.00 - 20.00 = -40.00.
    result = plan(
      claim("9003", billed: d("100.00"), paid: d("120.00"),
                    services: [ service("90837", d("100.00"), d("120.00"), [ adj("CO", "45", d("20.00")) ]) ])
    )

    unbalanced = assert_single_unbalanced_claim(result, "9003", :claim_does_not_balance)
    assert_equal d("-40.00"), unbalanced.difference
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
  # -- no amount lost --------------------------------------------------------
  #
  # One entry per amount, however alike two of them are, and each amount and
  # each identifying String exactly as it was when the plan was made.

  def test_two_value_equal_service_lines_each_post_their_adjustment
    date = Date.new(2026, 9, 2)
    line = -> { service("90837", d("100.00"), d("60.00"), [ adj("CO", "45", d("40.00")) ]) }
    result = plan(claim("9003", billed: d("200.00"), paid: d("120.00"), services: [ line.call, line.call ]))

    assert_equal line.call, line.call
    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9003", "PAYER-CTL-9003", :payer_payment, d("120.00"), nil, nil, nil, nil ],
      [ "CLM-9003", "PAYER-CTL-9003", :contractual_adjustment, d("40.00"), "CO", "45", "90837", date ],
      [ "CLM-9003", "PAYER-CTL-9003", :contractual_adjustment, d("40.00"), "CO", "45", "90837", date ]
    ], rows(result.entries)
    assert_equal d("200.00"), result.entries.sum(BigDecimal("0"), &:amount)
  end

  def test_value_equal_adjustments_on_a_line_and_on_the_claim_are_all_posted
    # Claim: 400.00 = 200.00 + 2 x 50.00 (claim level) + 2 x 50.00 (line).
    # Line: 400.00 = 300.00 + 2 x 50.00.
    date = Date.new(2026, 9, 2)
    co45 = -> { adj("CO", "45", d("50.00")) }
    result = plan(
      claim("9004", billed: d("400.00"), paid: d("200.00"),
                    adjustments: [ co45.call, co45.call ],
                    services: [ service("90837", d("400.00"), d("300.00"), [ co45.call, co45.call ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9004", "PAYER-CTL-9004", :payer_payment, d("200.00"), nil, nil, nil, nil ],
      [ "CLM-9004", "PAYER-CTL-9004", :contractual_adjustment, d("50.00"), "CO", "45", nil, nil ],
      [ "CLM-9004", "PAYER-CTL-9004", :contractual_adjustment, d("50.00"), "CO", "45", nil, nil ],
      [ "CLM-9004", "PAYER-CTL-9004", :contractual_adjustment, d("50.00"), "CO", "45", "90837", date ],
      [ "CLM-9004", "PAYER-CTL-9004", :contractual_adjustment, d("50.00"), "CO", "45", "90837", date ]
    ], rows(result.entries)
    assert_equal d("400.00"), result.entries.sum(BigDecimal("0"), &:amount)
  end

  def test_balanced_sub_cent_claim_posts_its_amounts_without_rounding
    # 100.005 = 100.004 + PR-1 0.001.
    result = plan(
      claim("9005", billed: d("100.005"), paid: d("100.004"), adjustments: [ adj("PR", "1", d("0.001")) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9005", "PAYER-CTL-9005", :payer_payment, d("100.004"), nil, nil, nil, nil ],
      [ "CLM-9005", "PAYER-CTL-9005", :patient_responsibility, d("0.001"), "PR", "1", nil, nil ]
    ], rows(result.entries)
    assert_equal %w[100.004 0.001], result.entries.map { |entry| entry.amount.to_s("F") }
    assert_equal d("100.005"), result.entries.sum(BigDecimal("0"), &:amount)
  end

  def test_balanced_sub_cent_service_line_posts_its_amounts_without_rounding
    result = plan(
      claim("9006", billed: d("100.005"), paid: d("100.004"),
                    services: [ service("90837", d("100.005"), d("100.004"), [ adj("PR", "1", d("0.001")) ]) ])
    )

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9006", "PAYER-CTL-9006", :payer_payment, d("100.004"), nil, nil, nil, nil ],
      [ "CLM-9006", "PAYER-CTL-9006", :patient_responsibility, d("0.001"), "PR", "1", "90837",
        Date.new(2026, 9, 2) ]
    ], rows(result.entries)
    assert_equal %w[100.004 0.001], result.entries.map { |entry| entry.amount.to_s("F") }
    assert_equal d("100.005"), result.entries.sum(BigDecimal("0"), &:amount)
  end

  def test_entries_keep_their_strings_when_the_callers_strings_are_mutated_later
    identifier = +"CLM-9007"
    control = +"PAYER-CTL-9007"
    claim_reason = +"2"
    line_reason = +"45"
    result = plan(
      claim("9007", billed: d("200.00"), paid: d("140.00"), identifier: identifier, control: control,
                    adjustments: [ adj("PR", claim_reason, d("10.00")) ],
                    services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", line_reason, d("50.00")) ]) ])
    )
    [ identifier, control, claim_reason, line_reason ].each { |value| value << "-CHANGED" }

    assert_empty result.unbalanced
    assert_equal [
      [ "CLM-9007", "PAYER-CTL-9007", :payer_payment, d("140.00"), nil, nil, nil, nil ],
      [ "CLM-9007", "PAYER-CTL-9007", :patient_responsibility, d("10.00"), "PR", "2", nil, nil ],
      [ "CLM-9007", "PAYER-CTL-9007", :contractual_adjustment, d("50.00"), "CO", "45", "90837",
        Date.new(2026, 9, 2) ]
    ], rows(result.entries)
    result.entries.each do |entry|
      assert_predicate entry.claim_identifier, :frozen?, "claim identifier of #{entry.inspect}"
      assert_predicate entry.payer_control_number, :frozen?, "payer control number of #{entry.inspect}"
    end
    assert(result.entries.drop(1).all? { |entry| entry.reason_code.frozen? }, "reason codes must be frozen")
  end

  # -- spec gaps closed for #749: hold rule, both balance directions, later elements

  # The refused claim of each own-refusal reason, built with CLM-9500 and the
  # given payer control number. Every case is [label, reason, difference,
  # refused claims, twin first?]; the twin is a sound claim sharing CLM-9500.
  def hold_cases
    refused = "PAYER-CTL-9501"
    line_adj = [ adj("CO", "45", d("20.00")) ]
    shared = { identifier: "CLM-9500", control: refused }
    [
      [ "claim not determinable", :claim_not_determinable, nil, false,
        [ claim("9501", **sound(status: "ABC"), **shared) ] ],
      [ "claim not unique", :claim_not_unique, nil, true,
        [ claim("9501", **sound, **shared), claim("9501", **sound, **shared) ] ],
      [ "status not postable", :claim_status_not_postable, nil, false,
        [ claim("9501", **sound(status: "5"), **shared) ] ],
      [ "amount not determinable", :amount_not_determinable, nil, true,
        [ claim("9501", **sound(paid: 150.0), **shared) ] ],
      [ "reversal sign ambiguous", :reversal_sign_ambiguous, nil, false,
        [ claim("9501", **sound_reversal(paid: d("150.00")), **shared) ] ],
      [ "negative amount not reversal", :negative_amount_not_reversal, nil, true,
        [ claim("9501", **sound(billed: d("-200.00")), **shared) ] ],
      [ "claim does not balance", :claim_does_not_balance, d("10.00"), false,
        [ claim("9501", **sound(paid: d("140.00")), **shared) ] ],
      [ "service line does not balance", :service_line_does_not_balance, d("30.00"), true,
        [ claim("9501", billed: d("200.00"), paid: d("150.00"), adjustments: [ adj("CO", "45", d("30.00")) ],
                        services: [ service("90837", d("200.00"), d("150.00"), line_adj) ], **shared) ] ],
      [ "service lines do not sum to claim", :service_lines_do_not_sum_to_claim, d("100.00"), false,
        [ claim("9501", billed: d("200.00"), paid: d("150.00"), adjustments: [ adj("CO", "45", d("25.00")) ],
                        services: [ service("90837", d("100.00"), d("75.00"), [ adj("CO", "45", d("25.00")) ]) ],
                        **shared) ] ]
    ]
  end

  def test_every_own_refusal_reason_holds_a_sound_claim_sharing_its_identifier
    hold_cases.each do |label, reason, difference, twin_first, refused|
      twin = claim("9502", **sound, identifier: "CLM-9500")
      unrelated = balanced_claim
      group = twin_first ? [ twin, *refused ] : [ *refused, twin ]
      result = plan(unrelated, *group)

      expected_group = group.map do |clm|
        if clm.equal?(twin)
          [ "CLM-9500", "PAYER-CTL-9502", :related_claim_refused, nil ]
        else
          [ "CLM-9500", "PAYER-CTL-9501", reason, difference ]
        end
      end
      assert_equal expected_group, refusals(result), label
      assert_equal balanced_rows, rows(result.entries), label
    end
  end

  def test_a_refusal_holds_its_twin_whichever_comes_first
    hold_cases.each do |label, reason, difference, _twin_first, refused|
      [ true, false ].each do |twin_first|
        twin = claim("9502", **sound, identifier: "CLM-9500")
        group = twin_first ? [ twin, *refused ] : [ *refused, twin ]
        result = plan(*group, balanced_claim)

        assert_includes refusals(result), [ "CLM-9500", "PAYER-CTL-9502", :related_claim_refused, nil ], label
        assert_includes refusals(result), [ "CLM-9500", "PAYER-CTL-9501", reason, difference ], label
        assert_equal balanced_rows, rows(result.entries), "#{label} twin_first=#{twin_first}"
      end
    end
  end

  # -- service-line checks in both directions

  def test_overexplained_service_line_reports_a_negative_difference_while_the_claim_balances
    result = plan(
      claim("9511", billed: d("200.00"), paid: d("150.00"), adjustments: [ adj("PR", "2", d("-10.00")) ],
                    services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("60.00")) ]) ]),
      balanced_claim
    )

    assert_equal [ [ "CLM-9511", "PAYER-CTL-9511", :service_line_does_not_balance, d("-10.00") ] ], refusals(result)
    assert_equal balanced_rows, rows(result.entries)
  end

  def test_underexplained_service_line_reports_a_positive_difference_while_the_claim_balances
    result = plan(
      claim("9512", billed: d("200.00"), paid: d("150.00"), adjustments: [ adj("PR", "2", d("10.00")) ],
                    services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("40.00")) ]) ]),
      balanced_claim
    )

    assert_equal [ [ "CLM-9512", "PAYER-CTL-9512", :service_line_does_not_balance, d("10.00") ] ], refusals(result)
    assert_equal balanced_rows, rows(result.entries)
  end

  def test_overexplained_second_service_line_reports_a_negative_difference
    result = plan(
      claim("9513", billed: d("300.00"), paid: d("225.00"), adjustments: [ adj("PR", "2", d("-5.00")) ],
                    services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]),
                                service("90834", d("100.00"), d("75.00"), [ adj("CO", "45", d("30.00")) ]) ]),
      balanced_claim
    )

    assert_equal [ [ "CLM-9513", "PAYER-CTL-9513", :service_line_does_not_balance, d("-5.00") ] ], refusals(result)
    assert_equal balanced_rows, rows(result.entries)
  end

  def test_service_lines_summing_to_more_than_the_claim_billed_amount_report_a_negative_difference
    result = plan(
      claim("9514", billed: d("100.00"), paid: d("75.00"), adjustments: [ adj("PR", "2", d("-5.00")) ],
                    services: [ service("90837", d("60.00"), d("45.00"), [ adj("CO", "45", d("15.00")) ]),
                                service("90834", d("60.00"), d("45.00"), [ adj("CO", "45", d("15.00")) ]) ]),
      balanced_claim
    )

    assert_equal [ [ "CLM-9514", "PAYER-CTL-9514", :service_lines_do_not_sum_to_claim, d("-20.00") ] ],
                 refusals(result)
    assert_equal balanced_rows, rows(result.entries)
  end

  def test_service_lines_summing_to_less_than_the_claim_billed_amount_report_a_positive_difference
    result = plan(
      claim("9515", billed: d("200.00"), paid: d("150.00"), adjustments: [ adj("PR", "2", d("25.00")) ],
                    services: [ service("90837", d("100.00"), d("75.00"), [ adj("CO", "45", d("25.00")) ]) ]),
      balanced_claim
    )

    assert_equal [ [ "CLM-9515", "PAYER-CTL-9515", :service_lines_do_not_sum_to_claim, d("100.00") ] ],
                 refusals(result)
    assert_equal balanced_rows, rows(result.entries)
  end

  # -- later elements of every list

  def second_line(billed: d("100.00"), paid: d("75.00"), adjustments: [ adj("CO", "45", d("25.00")) ])
    service("90834", billed, paid, adjustments)
  end

  def two_line_claim_attributes(**overrides)
    { billed: d("300.00"), paid: d("225.00"),
      services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]), second_line ] }
      .merge(overrides)
  end

  def test_non_reversal_with_only_a_negative_second_line_amount_is_refused
    { "billed" => second_line(billed: d("-100.00")), "paid" => second_line(paid: d("-75.00")) }.each do |label, line|
      services = [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]), line ]
      assert_negative_amount_not_reversal("9521", "second line #{label}",
                                          **two_line_claim_attributes(services: services))
    end
  end

  def test_reversal_with_only_a_positive_second_line_amount_is_ambiguous
    first = service("90837", d("-200.00"), d("-150.00"), [ adj("CO", "45", d("-50.00")) ])
    negative_line = { billed: d("-100.00"), paid: d("-75.00"), adjustments: [ adj("CO", "45", d("-25.00")) ] }
    {
      "billed" => negative_line.merge(billed: d("100.00")),
      "paid" => negative_line.merge(paid: d("75.00")),
      "adjustment" => negative_line.merge(adjustments: [ adj("CO", "45", d("25.00")) ])
    }.each do |label, line|
      assert_reversal_sign_ambiguous("9522", **two_line_claim_attributes(
        billed: d("-300.00"), paid: d("-225.00"), services: [ first, second_line(**line) ]
      ))
      refute_nil label
    end
  end

  def test_reversal_with_only_a_positive_second_adjustment_is_ambiguous
    negative = adj("CO", "45", d("-25.00"))
    positive = adj("PR", "2", d("25.00"))
    assert_reversal_sign_ambiguous("9523", billed: d("-100.00"), paid: d("-50.00"),
                                           adjustments: [ negative, positive ])
    line = service("90837", d("-100.00"), d("-50.00"), [ negative, positive ])
    assert_reversal_sign_ambiguous("9524", billed: d("-100.00"), paid: d("-50.00"), services: [ line ])
  end

  def test_amount_on_only_a_later_adjustment_or_line_that_is_not_a_finite_decimal_is_not_determinable
    bad_amounts = { "float" => 1.5, "nil" => nil, "NaN" => BigDecimal("NaN"), "Infinity" => BigDecimal("Infinity"),
                    "integer" => 5, "string" => "5.00" }
    good = adj("CO", "45", d("40.00"))
    bad_amounts.each do |label, amount|
      assert_amount_not_determinable("9531", billed: d("100.00"), paid: d("60.00"),
                                             adjustments: [ good, adj("PR", "2", amount) ])
      line = service("90837", d("100.00"), d("60.00"), [ good, adj("PR", "2", amount) ])
      assert_amount_not_determinable("9532", billed: d("100.00"), paid: d("60.00"), services: [ line ])
      assert_amount_not_determinable("9533", **two_line_claim_attributes(
        services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]),
                    second_line(billed: amount) ]
      ))
      assert_amount_not_determinable("9534", **two_line_claim_attributes(
        services: [ service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ]),
                    second_line(paid: amount) ]
      ))
      refute_nil label
    end
  end

  def test_shape_problem_on_only_a_later_element_is_not_determinable
    first = service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ])
    impostor_line = LookalikeService.new("90834", d("100.00"), d("75.00"), Date.new(2026, 9, 2),
                                         [ adj("CO", "45", d("25.00")) ])
    impostor_adj = LookalikeAdjustment.new("CO", "45", d("25.00"), nil)
    good = adj("CO", "45", d("25.00"))

    assert_claim_not_determinable("9541", "second service is not a service",
                                  **two_line_claim_attributes(services: [ first, impostor_line ]))
    assert_claim_not_determinable("9542", "second claim adjustment is not an adjustment",
                                  billed: d("100.00"), paid: d("50.00"), adjustments: [ good, impostor_adj ])
    line = service("90837", d("100.00"), d("50.00"), [ good, impostor_adj ])
    assert_claim_not_determinable("9543", "second service adjustment is not an adjustment",
                                  billed: d("100.00"), paid: d("50.00"), services: [ line ])
    later_line = second_line(adjustments: [ good, impostor_adj ])
    assert_claim_not_determinable("9544", "adjustment of the second service is not an adjustment",
                                  **two_line_claim_attributes(services: [ first, later_line ]))
  end

  def test_reason_code_that_cannot_be_read_on_only_a_later_adjustment_is_not_determinable
    first = service("90837", d("200.00"), d("150.00"), [ adj("CO", "45", d("50.00")) ])
    good = adj("CO", "45", d("25.00"))
    [ nil, "", "  ", unreadable("4"), 45 ].each do |reason|
      bad = adj("PR", reason, d("25.00"))
      label = "reason #{reason.inspect}"
      assert_claim_not_determinable("9551", label, billed: d("100.00"), paid: d("50.00"), adjustments: [ good, bad ])
      line = service("90837", d("100.00"), d("50.00"), [ good, bad ])
      assert_claim_not_determinable("9552", label, billed: d("100.00"), paid: d("50.00"), services: [ line ])
      assert_claim_not_determinable("9553", label,
                                    **two_line_claim_attributes(services: [ first, second_line(adjustments: [ bad ]) ]))
    end
  end
end
