# frozen_string_literal: true

require "test_helper"

# corvid#609 (slice 1): the ledger obligates against a Corvid-owned allowance.
# It says "determined no" (:insufficient_allowance) apart from "could not
# determine" (:could_not_determine); a missing allowance never reads as money.
class Corvid::PrcBudgetLedgerTest < ActiveSupport::TestCase
  TENANT = "tnt_609"
  OTHER_TENANT = "tnt_609_other"
  FAC_A = "fac_609_a"
  STAFF = "staff_609_1"
  REFERRAL = "ref_609_1"

  def create_allowance!(tenant: TENANT, **attrs)
    with_tenant(tenant) do
      Corvid::PrcBudgetAllowance.create!(
        {
          facility_identifier: FAC_A,
          fiscal_year: 2026,
          amount_cents: 10_000,
          currency_iso: "USD",
          recorded_by_identifier: STAFF,
          source_note: "synthetic allowance note"
        }.merge(attrs)
      )
    end
  end

  def ledger(tenant = TENANT)
    Corvid::PrcBudgetLedger.new(tenant: tenant)
  end

  def obligate(allowance_id, tenant: TENANT, **overrides)
    ledger(tenant).obligate(
      **{
        allowance_id: allowance_id,
        amount_cents: 2_500,
        currency_iso: "USD",
        referral_identifier: REFERRAL,
        recorded_by_identifier: STAFF
      }.merge(overrides)
    )
  end

  def obligation_count
    Corvid::PrcBudgetObligation.unscoped.count
  end

  def obligated_sum(allowance_id)
    Corvid::PrcBudgetObligation.unscoped.where(prc_budget_allowance_id: allowance_id).sum(:amount_cents)
  end

  # -- construction ---------------------------------------------------------

  test "a blank tenant raises MissingTenantContextError" do
    [ nil, "", "   " ].each do |blank|
      assert_raises(Corvid::MissingTenantContextError, "tenant #{blank.inspect}") do
        Corvid::PrcBudgetLedger.new(tenant: blank)
      end
    end
  end

  test "a blank tenant is never filled from the ambient TenantContext" do
    with_tenant(TENANT) do
      assert_raises(Corvid::MissingTenantContextError) do
        Corvid::PrcBudgetLedger.new(tenant: nil)
      end
    end
  end

  test "tenant is a required keyword" do
    assert_raises(ArgumentError) { Corvid::PrcBudgetLedger.new }
  end

  # -- ambient tenant guard -------------------------------------------------

  test "remaining_cents raises CrossTenantAccessError when the ambient tenant differs" do
    allowance = create_allowance!
    service = ledger(TENANT)

    with_tenant(OTHER_TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) { service.remaining_cents(allowance.id) }
    end
  end

  test "obligate raises CrossTenantAccessError when the ambient tenant differs and inserts nothing" do
    allowance = create_allowance!

    with_tenant(OTHER_TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) { obligate(allowance.id) }
    end
    assert_equal 0, obligation_count
  end

  test "remaining_cents works with no ambient tenant" do
    allowance = create_allowance!

    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_equal 10_000, ledger.remaining_cents(allowance.id)
    assert_nil Corvid::TenantContext.current_tenant_identifier, "the ledger must restore the ambient tenant"
  end

  test "obligate works with no ambient tenant" do
    allowance = create_allowance!

    assert_nil Corvid::TenantContext.current_tenant_identifier
    result = obligate(allowance.id)

    assert_equal :obligated, result.status
    assert_equal TENANT, result.obligation.tenant_identifier
    assert_nil Corvid::TenantContext.current_tenant_identifier, "the ledger must restore the ambient tenant"
  end

  test "the ledger works when the ambient tenant matches" do
    allowance = create_allowance!

    with_tenant(TENANT) do
      assert_equal :obligated, obligate(allowance.id).status
      assert_equal 7_500, ledger.remaining_cents(allowance.id)
    end
  end

  # -- remaining_cents ------------------------------------------------------

  test "remaining_cents is the full allowance when nothing is obligated" do
    allowance = create_allowance!(amount_cents: 10_000)

    remaining = ledger.remaining_cents(allowance.id)

    assert_instance_of Integer, remaining
    assert_equal 10_000, remaining
  end

  test "remaining_cents is the allowance minus the sum of its obligations" do
    allowance = create_allowance!(amount_cents: 10_000)
    obligate(allowance.id, amount_cents: 2_500)
    obligate(allowance.id, amount_cents: 1_250, referral_identifier: "ref_609_2")

    assert_equal 6_250, ledger.remaining_cents(allowance.id)
  end

  test "remaining_cents counts only the named allowance's obligations" do
    first = create_allowance!(amount_cents: 10_000)
    second = create_allowance!(amount_cents: 8_000, fiscal_year: 2027)
    obligate(first.id, amount_cents: 4_000)

    assert_equal 6_000, ledger.remaining_cents(first.id)
    assert_equal 8_000, ledger.remaining_cents(second.id)
  end

  test "remaining_cents is nil for an unknown allowance id" do
    allowance = create_allowance!

    assert_nil ledger.remaining_cents(allowance.id + 100_000)
  end

  test "remaining_cents is nil for a nil allowance id" do
    create_allowance!

    assert_nil ledger.remaining_cents(nil)
  end

  test "remaining_cents is nil for another tenant's allowance, never 0 or the full amount" do
    foreign = create_allowance!(tenant: OTHER_TENANT, amount_cents: 10_000)

    assert_nil ledger(TENANT).remaining_cents(foreign.id)
    assert_equal 10_000, ledger(OTHER_TENANT).remaining_cents(foreign.id)
  end

  # -- obligate: Result -----------------------------------------------------

  test "obligate returns a Result with the documented readers" do
    allowance = create_allowance!

    result = obligate(allowance.id)

    assert_instance_of Corvid::PrcBudgetLedger::Result, result
    %i[status obligation remaining_cents reason obligated?].each do |reader|
      assert_respond_to result, reader
    end
  end

  # -- obligate: obligated --------------------------------------------------

  test "obligate within the remainder persists an obligation" do
    allowance = create_allowance!(amount_cents: 10_000)

    result = obligate(allowance.id, amount_cents: 2_500)

    assert_equal :obligated, result.status
    assert_equal true, result.obligated?
    assert_instance_of Corvid::PrcBudgetObligation, result.obligation
    assert result.obligation.persisted?
    assert_equal 1, obligation_count

    stored = Corvid::PrcBudgetObligation.unscoped.find(result.obligation.id)
    assert_equal TENANT, stored.tenant_identifier
    assert_equal allowance.id, stored.prc_budget_allowance_id
    assert_equal 2_500, stored.amount_cents
    assert_equal "USD", stored.currency_iso
    assert_equal REFERRAL, stored.referral_identifier
    assert_equal STAFF, stored.recorded_by_identifier
  end

  test "an obligated result reports the remainder after this obligation" do
    allowance = create_allowance!(amount_cents: 10_000)

    result = obligate(allowance.id, amount_cents: 2_500)

    assert_instance_of Integer, result.remaining_cents
    assert_equal 7_500, result.remaining_cents
    assert_equal 7_500, ledger.remaining_cents(allowance.id)
  end

  test "obligating exactly the remainder is allowed and leaves zero" do
    allowance = create_allowance!(amount_cents: 10_000)
    obligate(allowance.id, amount_cents: 4_000)

    result = obligate(allowance.id, amount_cents: 6_000, referral_identifier: "ref_609_2")

    assert_equal :obligated, result.status
    assert_equal 0, result.remaining_cents
    assert_equal 0, ledger.remaining_cents(allowance.id)
    assert_equal 10_000, obligated_sum(allowance.id)
  end

  test "obligating the whole allowance at once is allowed" do
    allowance = create_allowance!(amount_cents: 10_000)

    result = obligate(allowance.id, amount_cents: 10_000)

    assert_equal :obligated, result.status
    assert_equal 0, result.remaining_cents
  end

  # -- obligate: insufficient_allowance (determined no) ---------------------

  test "obligating one cent more than the remainder is insufficient and inserts nothing" do
    allowance = create_allowance!(amount_cents: 10_000)
    obligate(allowance.id, amount_cents: 4_000)

    result = obligate(allowance.id, amount_cents: 6_001, referral_identifier: "ref_609_2")

    assert_equal :insufficient_allowance, result.status
    assert_equal false, result.obligated?
    assert_nil result.obligation
    assert_equal 6_000, result.remaining_cents
    assert_equal 1, obligation_count
    assert_equal 6_000, ledger.remaining_cents(allowance.id)
  end

  test "obligating more than a fresh allowance is insufficient" do
    allowance = create_allowance!(amount_cents: 10_000)

    result = obligate(allowance.id, amount_cents: 10_001)

    assert_equal :insufficient_allowance, result.status
    assert_equal 10_000, result.remaining_cents
    assert_equal 0, obligation_count
  end

  test "a fully obligated allowance refuses one more cent and the remainder never goes negative" do
    allowance = create_allowance!(amount_cents: 10_000)
    obligate(allowance.id, amount_cents: 10_000)

    result = obligate(allowance.id, amount_cents: 1, referral_identifier: "ref_609_2")

    assert_equal :insufficient_allowance, result.status
    assert_equal 0, result.remaining_cents
    assert_equal 0, ledger.remaining_cents(allowance.id)
    assert_equal 10_000, obligated_sum(allowance.id)
  end

  test "an insufficient result gives a reason" do
    allowance = create_allowance!(amount_cents: 10_000)

    result = obligate(allowance.id, amount_cents: 10_001)

    assert_kind_of String, result.reason
    assert result.reason.present?
  end

  # -- obligate: could_not_determine ----------------------------------------

  test "a nil allowance id could not be determined" do
    create_allowance!

    result = nil
    assert_nothing_raised { result = obligate(nil) }

    assert_equal :could_not_determine, result.status
    assert_equal false, result.obligated?
    assert_nil result.obligation
    assert_nil result.remaining_cents
    assert_equal 0, obligation_count
  end

  test "an unknown allowance id could not be determined" do
    allowance = create_allowance!

    result = nil
    assert_nothing_raised { result = obligate(allowance.id + 100_000) }

    assert_equal :could_not_determine, result.status
    assert_nil result.obligation
    assert_nil result.remaining_cents
    assert_equal 0, obligation_count
  end

  test "another tenant's allowance could not be determined and is not drawn on" do
    foreign = create_allowance!(tenant: OTHER_TENANT, amount_cents: 10_000)

    result = nil
    assert_nothing_raised { result = obligate(foreign.id, tenant: TENANT) }

    assert_equal :could_not_determine, result.status
    assert_equal false, result.obligated?
    assert_nil result.obligation
    assert_nil result.remaining_cents
    assert_equal 0, obligation_count
    assert_equal 10_000, ledger(OTHER_TENANT).remaining_cents(foreign.id)
  end

  test "could_not_determine is distinct from insufficient_allowance and gives a reason" do
    allowance = create_allowance!

    result = obligate(allowance.id + 100_000)

    refute_equal :insufficient_allowance, result.status
    assert_kind_of String, result.reason
    assert result.reason.present?
  end

  # -- obligate: invalid_request --------------------------------------------

  test "a nil amount_cents is an invalid request" do
    allowance = create_allowance!

    result = nil
    assert_nothing_raised { result = obligate(allowance.id, amount_cents: nil) }

    assert_equal :invalid_request, result.status
    assert_equal false, result.obligated?
    assert_nil result.obligation
    assert_equal 0, obligation_count
  end

  test "a non-Integer amount_cents is an invalid request even when whole" do
    allowance = create_allowance!

    [ 100.0, 100.5, BigDecimal("100"), Rational(100, 1), "100" ].each do |bad|
      result = nil
      assert_nothing_raised { result = obligate(allowance.id, amount_cents: bad) }

      assert_equal :invalid_request, result.status, "#{bad.inspect} (#{bad.class}) should be refused"
      assert_nil result.obligation
    end
    assert_equal 0, obligation_count
    assert_equal 10_000, ledger.remaining_cents(allowance.id)
  end

  test "a zero or negative amount_cents is an invalid request" do
    allowance = create_allowance!

    [ 0, -1, -2_500 ].each do |bad|
      result = nil
      assert_nothing_raised { result = obligate(allowance.id, amount_cents: bad) }

      assert_equal :invalid_request, result.status, "#{bad.inspect} should be refused"
      assert_nil result.obligation
    end
    assert_equal 0, obligation_count
    assert_equal 10_000, ledger.remaining_cents(allowance.id)
  end

  test "a negative amount never increases the remainder" do
    allowance = create_allowance!(amount_cents: 10_000)
    obligate(allowance.id, amount_cents: 4_000)

    obligate(allowance.id, amount_cents: -4_000, referral_identifier: "ref_609_2")

    assert_equal 6_000, ledger.remaining_cents(allowance.id)
  end

  test "a currency_iso different from the allowance's is an invalid request" do
    allowance = create_allowance!(currency_iso: "USD")

    result = nil
    assert_nothing_raised { result = obligate(allowance.id, currency_iso: "CAD") }

    assert_equal :invalid_request, result.status
    assert_nil result.obligation
    assert_equal 0, obligation_count
    assert_equal 10_000, ledger.remaining_cents(allowance.id)
  end

  test "a nil currency_iso is an invalid request" do
    allowance = create_allowance!

    result = nil
    assert_nothing_raised { result = obligate(allowance.id, currency_iso: nil) }

    assert_equal :invalid_request, result.status
    assert_equal 0, obligation_count
  end

  test "a blank referral_identifier is an invalid request" do
    allowance = create_allowance!

    [ nil, "", "   " ].each do |blank|
      result = nil
      assert_nothing_raised { result = obligate(allowance.id, referral_identifier: blank) }

      assert_equal :invalid_request, result.status, "referral #{blank.inspect} should be refused"
      assert_nil result.obligation
    end
    assert_equal 0, obligation_count
  end

  test "a blank recorded_by_identifier is an invalid request" do
    allowance = create_allowance!

    [ nil, "", "   " ].each do |blank|
      result = nil
      assert_nothing_raised { result = obligate(allowance.id, recorded_by_identifier: blank) }

      assert_equal :invalid_request, result.status, "recorded_by #{blank.inspect} should be refused"
      assert_nil result.obligation
    end
    assert_equal 0, obligation_count
  end

  test "an invalid request gives a reason" do
    allowance = create_allowance!

    result = obligate(allowance.id, amount_cents: 0)

    assert_kind_of String, result.reason
    assert result.reason.present?
  end

  # -- obligate: locking ----------------------------------------------------

  test "obligate locks the allowance row FOR UPDATE before reading obligations" do
    allowance = create_allowance!
    service = ledger
    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      next if payload[:name] == "SCHEMA"

      statements << payload[:sql]
    end

    begin
      result = service.obligate(
        allowance_id: allowance.id,
        amount_cents: 2_500,
        currency_iso: "USD",
        referral_identifier: REFERRAL,
        recorded_by_identifier: STAFF
      )
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    assert_equal :obligated, result.status

    lock_index = statements.index do |sql|
      sql.match?(/\A\s*SELECT\b/i) && sql.include?("corvid_prc_budget_allowances") && sql.match?(/FOR UPDATE/i)
    end
    assert lock_index, "expected SELECT ... FROM corvid_prc_budget_allowances ... FOR UPDATE, got:\n#{statements.join("\n")}"

    read_index = statements.rindex do |sql|
      sql.match?(/\A\s*SELECT\b/i) && sql.include?("corvid_prc_budget_obligations")
    end
    assert read_index, "expected the obligations to be read"
    assert_operator lock_index, :<, read_index, "the allowance must be locked before the obligations are summed"

    insert_index = statements.index do |sql|
      sql.match?(/\A\s*INSERT\b/i) && sql.include?("corvid_prc_budget_obligations")
    end
    assert insert_index, "expected the obligation to be inserted"
    assert_operator read_index, :<, insert_index, "the obligation must be inserted after the sum is read"
  end
end
