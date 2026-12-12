# frozen_string_literal: true

require "test_helper"

# corvid#609: write paths the spec files do not name, which must refuse the
# same way.
class Corvid::PrcBudgetLedgerEntryTest < ActiveSupport::TestCase
  TENANT = "tnt_609_entry"
  STAFF = "staff_609_1"

  def create_allowance!(**attrs)
    Corvid::PrcBudgetAllowance.create!(
      { fiscal_year: 2026, amount_cents: 10_000, currency_iso: "USD", recorded_by_identifier: STAFF }.merge(attrs)
    )
  end

  def create_obligation!(allowance)
    Corvid::PrcBudgetObligation.create!(
      prc_budget_allowance_id: allowance.id,
      referral_identifier: "ref_609_entry",
      amount_cents: 2_500,
      currency_iso: "USD",
      recorded_by_identifier: STAFF
    )
  end

  def in_savepoint(&block)
    ActiveRecord::Base.transaction(requires_new: true, &block)
  end

  def obligation_snapshot
    Corvid::PrcBudgetObligation.unscoped.order(:id).map(&:attributes)
  end

  test "class-level delete, destroy_by, delete_by and touch_all are refused" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      snapshot = Corvid::PrcBudgetAllowance.unscoped.find(allowance.id).attributes

      [
        -> { Corvid::PrcBudgetAllowance.delete(allowance.id) },
        -> { Corvid::PrcBudgetAllowance.delete_by(id: allowance.id) },
        -> { Corvid::PrcBudgetAllowance.destroy_by(id: allowance.id) },
        -> { Corvid::PrcBudgetAllowance.destroy(allowance.id) },
        -> { Corvid::PrcBudgetAllowance.touch_all },
        -> { Corvid::PrcBudgetAllowance.update(allowance.id, amount_cents: 1) }
      ].each do |write|
        assert_raises(ActiveRecord::ReadOnlyRecord) { in_savepoint { write.call } }
      end

      assert_equal snapshot, Corvid::PrcBudgetAllowance.unscoped.find(allowance.id).attributes
    end
  end

  test "collection writes through the allowance's association are refused" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      obligation = create_obligation!(allowance)
      snapshot = obligation_snapshot

      [
        -> { allowance.prc_budget_obligations.destroy_all },
        -> { allowance.prc_budget_obligations.touch_all },
        -> { allowance.prc_budget_obligations.insert_all([ { referral_identifier: "x" } ]) },
        -> { allowance.prc_budget_obligations.where(id: obligation.id).update_all(amount_cents: 1) },
        -> { allowance.prc_budget_obligations.destroy(obligation) },
        -> { allowance.prc_budget_obligations.delete(obligation) },
        -> { allowance.prc_budget_obligations.clear }
      ].each do |write|
        assert_raises(ActiveRecord::ReadOnlyRecord) { in_savepoint { write.call } }
      end

      assert_equal snapshot, obligation_snapshot
    end
  end

  test "an allowance with obligations cannot be destroyed" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      create_obligation!(allowance)

      # The restrict callback fires before the read-only check; either refusal will do.
      assert_raises(ActiveRecord::DeleteRestrictionError, ActiveRecord::ReadOnlyRecord) do
        in_savepoint { allowance.destroy }
      end
      assert_equal 1, Corvid::PrcBudgetAllowance.unscoped.where(id: allowance.id).count
    end
  end

  test "a lower-case currency is refused even though money-rails knows it" do
    with_tenant(TENANT) do
      allowance = Corvid::PrcBudgetAllowance.new(
        fiscal_year: 2026, amount_cents: 1, currency_iso: "usd", recorded_by_identifier: STAFF
      )
      refute allowance.valid?
      assert allowance.errors[:currency_iso].any?
    end
  end
end
