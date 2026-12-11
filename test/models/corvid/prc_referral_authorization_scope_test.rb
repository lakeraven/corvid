# frozen_string_literal: true

require "test_helper"

module Corvid
  # Authorization scope on PrcReferral: columns, constraints, readers, and
  # record_authorized_usage! (issue #211). These tests specify the contract
  # for issue #211.
  class PrcReferralAuthorizationScopeTest < ActiveSupport::TestCase
    TENANT = "tnt_authscope"
    FACILITY = "fac_authscope"

    setup do
      Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
    end

    test "AUTHORIZATION_TYPES lists prospective concurrent and retrospective" do
      assert_equal %w[prospective concurrent retrospective], PrcReferral::AUTHORIZATION_TYPES
    end

    test "scoped columns default used counters to zero on a new authorized referral" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: 5, authorized_amount_cents: 50_000)
        assert_equal 0, referral.used_units
        assert_equal 0, referral.used_amount_cents
        assert_equal Money.from_cents(0, referral.currency_iso), referral.used_amount
      end
    end

    # -- remaining_units / remaining_amount ------------------------------------

    test "remaining_units is nil when authorized_units is nil" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: nil)
        assert_nil referral.remaining_units
      end
    end

    test "remaining_units subtracts used_units" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: 10, used_units: 3)
        assert_equal 7, referral.remaining_units
      end
    end

    test "remaining_amount is nil when authorized_amount is not recorded" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: nil)
        assert_nil referral.remaining_amount
      end
    end

    test "remaining_amount is exact cent arithmetic in referral currency" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_amount_cents: 100_000,
          used_amount_cents: 33_333
        )
        assert_equal Money.from_cents(66_667, "USD"), referral.remaining_amount
      end
    end

    # -- expiration readers ----------------------------------------------------

    test "days_until_expiration is nil without authorized_through" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_through: nil)
        assert_nil referral.days_until_expiration
      end
    end

    test "days_until_expiration is authorized_through minus on" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-10 12:00:00 UTC") do
          referral = scoped_authorized_referral(
            authorized_from: Date.new(2026, 6, 1),
            authorized_through: Date.new(2026, 6, 20)
          )
          assert_equal 10, referral.days_until_expiration
          assert_equal 5, referral.days_until_expiration(Date.new(2026, 6, 15))
        end
      end
    end

    test "days_until_expiration is negative once past authorized_through" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_from: Date.new(2025, 12, 1),
          authorized_through: Date.new(2026, 1, 1)
        )
        assert_equal(-151, referral.days_until_expiration(Date.new(2026, 6, 1)))
      end
    end

    test "expired? is false when authorized_through is absent" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_through: nil)
        refute referral.expired?
      end
    end

    test "expired? is false on the last valid day" do
      with_tenant(TENANT) do
        through = Date.new(2026, 6, 30)
        referral = scoped_authorized_referral(
          authorized_from: Date.new(2026, 6, 1),
          authorized_through: through
        )
        refute referral.expired?(through)
      end
    end

    test "expired? is true the day after authorized_through" do
      with_tenant(TENANT) do
        through = Date.new(2026, 6, 30)
        referral = scoped_authorized_referral(
          authorized_from: Date.new(2026, 6, 1),
          authorized_through: through
        )
        assert referral.expired?(through + 1)
      end
    end

    test "units_exhausted? is false when authorized_units is nil" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: nil, used_units: 0)
        refute referral.units_exhausted?
      end
    end

    test "units_exhausted? is true when used_units reaches authorized_units" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: 4, used_units: 4)
        assert referral.units_exhausted?
      end
    end

    # -- authorization_validity --------------------------------------------------

    test "authorization_validity is undetermined when a date bound is missing" do
      with_tenant(TENANT) do
        missing_through = scoped_authorized_referral(authorized_through: nil)
        assert_equal :undetermined, missing_through.authorization_validity

        missing_from = scoped_authorized_referral(authorized_from: nil)
        assert_equal :undetermined, missing_from.authorization_validity
      end
    end

    test "authorization_validity is not_yet_valid before authorized_from" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-05-31 12:00:00 UTC") do
          referral = scoped_authorized_referral(
            authorized_from: Date.new(2026, 6, 1),
            authorized_through: Date.new(2026, 6, 30)
          )
          assert_equal :not_yet_valid, referral.authorization_validity
        end
      end
    end

    test "authorization_validity is valid on inclusive bounds" do
      with_tenant(TENANT) do
        from = Date.new(2026, 6, 1)
        through = Date.new(2026, 6, 30)
        referral = scoped_authorized_referral(authorized_from: from, authorized_through: through)
        assert_equal :valid, referral.authorization_validity(from)
        assert_equal :valid, referral.authorization_validity(through)
      end
    end

    test "authorization_validity is expired after authorized_through" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_from: Date.new(2026, 6, 1),
          authorized_through: Date.new(2026, 6, 30)
        )
        assert_equal :expired, referral.authorization_validity(Date.new(2026, 7, 1))
      end
    end

    # -- model validations -----------------------------------------------------

    test "authorized_units rejects a non-integer string without casting" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.authorized_units = "12abc"
        refute referral.valid?
        assert referral.errors[:authorized_units].present?
      end
    end

    test "authorized_units rejects a decimal string" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.authorized_units = "1.5"
        refute referral.valid?
        assert referral.errors[:authorized_units].present?
      end
    end

    test "unparseable authorized_from makes the record invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.authorized_from = "not-a-date"
        refute referral.valid?
        assert referral.errors[:authorized_from].present?
        refute_nil referral.authorized_from_before_type_cast
      end
    end

    test "unparseable authorized_through makes the record invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.authorized_through = "2026-13-45"
        refute referral.valid?
        assert referral.errors[:authorized_through].present?
      end
    end

    test "authorized_from after authorized_through is invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.authorized_from = Date.new(2026, 7, 1)
        referral.authorized_through = Date.new(2026, 6, 1)
        refute referral.valid?
        assert referral.errors[:authorized_from].present? || referral.errors[:authorized_through].present?
      end
    end

    test "authorization_type outside AUTHORIZATION_TYPES is invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorization_type: "retrospective")
        referral.authorization_type = "open_ended"
        refute referral.valid?
        assert referral.errors[:authorization_type].present?
      end
    end

    test "negative authorized_amount is invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.authorized_amount = Money.from_cents(-1, "USD")
        refute referral.valid?
        assert referral.errors[:authorized_amount].present?
      end
    end

    test "used_units greater than authorized_units is invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: 2)
        referral.used_units = 3
        refute referral.valid?
        assert referral.errors[:used_units].present?
      end
    end

    test "used_units positive with nil authorized_units is invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: nil)
        referral.used_units = 1
        refute referral.valid?
        assert referral.errors[:used_units].present?
      end
    end

    test "used_amount greater than authorized_amount is invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 1_000)
        referral.used_amount_cents = 1_001
        refute referral.valid?
        assert referral.errors[:used_amount].present?
      end
    end

    test "used_amount positive with nil authorized_amount is invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: nil)
        referral.used_amount_cents = 100
        refute referral.valid?
        assert referral.errors[:used_amount].present?
      end
    end

    # -- database check constraints --------------------------------------------

    test "database rejects negative authorized_units" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: 1)
        assert_db_check_violation { referral.update_columns(authorized_units: -1) }
      end
    end

    test "database rejects negative used_units" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        assert_db_check_violation { referral.update_columns(used_units: -1) }
      end
    end

    test "database rejects negative authorized_amount_cents" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 100)
        assert_db_check_violation { referral.update_columns(authorized_amount_cents: -1) }
      end
    end

    test "database rejects negative used_amount_cents" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        assert_db_check_violation { referral.update_columns(used_amount_cents: -1) }
      end
    end

    test "database rejects used_units above authorized_units when capped" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: 2, used_units: 0)
        assert_db_check_violation { referral.update_columns(used_units: 3) }
      end
    end

    test "database rejects used_units when authorized_units is null" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: nil, used_units: 0)
        assert_db_check_violation { referral.update_columns(used_units: 1) }
      end
    end

    test "database rejects used_amount_cents above authorized_amount_cents when capped" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 500, used_amount_cents: 0)
        assert_db_check_violation { referral.update_columns(used_amount_cents: 501) }
      end
    end

    test "database rejects used_amount_cents when authorized_amount_cents is null" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: nil, used_amount_cents: 0)
        assert_db_check_violation { referral.update_columns(used_amount_cents: 1) }
      end
    end

    test "database rejects authorized_from after authorized_through" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_from: Date.new(2026, 1, 1),
          authorized_through: Date.new(2026, 2, 1)
        )
        assert_db_check_violation do
          referral.update_columns(
            authorized_from: Date.new(2026, 3, 1),
            authorized_through: Date.new(2026, 2, 1)
          )
        end
      end
    end

    test "database rejects authorization_type outside allowed values" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorization_type: "prospective")
        assert_db_check_violation { referral.update_columns(authorization_type: "invalid_type") }
      end
    end

    # -- record_authorized_usage! success paths --------------------------------

    test "record_authorized_usage! increments used_units and returns the referral" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: 5, used_units: 1)
          result = referral.record_authorized_usage!(units: 2)
          assert_same referral, result
          referral.reload
          assert_equal 3, referral.used_units
        end
      end
    end

    test "record_authorized_usage! increments used_amount when amount is given" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(
            authorized_amount_cents: 10_000,
            used_amount_cents: 1_000
          )
          draw = Money.from_cents(2_500, referral.currency_iso)
          referral.record_authorized_usage!(units: 0, amount: draw)
          referral.reload
          assert_equal 3_500, referral.used_amount_cents
        end
      end
    end

    test "record_authorized_usage! allows drawing the exact remaining balance then refuses further units" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: 1, used_units: 0)
          referral.record_authorized_usage!(units: 1)
          assert referral.reload.units_exhausted?

          error = assert_raises(PrcReferral::AuthorizationUsageRefused) { referral.record_authorized_usage!(units: 1) }
          assert_equal :insufficient_units, error.reason
          assert_equal 1, referral.reload.used_units
        end
      end
    end

    # -- record_authorized_usage! refusals (ordered contract) ------------------

    test "record_authorized_usage! refuses when referral is not authorized" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: 3)
          referral.update_column(:status, "draft")
          referral.reload

          error = assert_raises(PrcReferral::AuthorizationUsageRefused) { referral.record_authorized_usage!(units: 1) }
          assert_equal :not_authorized, error.reason
          assert_equal 0, referral.reload.used_units
        end
      end
    end

    test "record_authorized_usage! refuses validity_undetermined when a date is missing" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_through: nil, authorized_units: 2)
        error = assert_raises(PrcReferral::AuthorizationUsageRefused) { referral.record_authorized_usage!(units: 1) }
        assert_equal :validity_undetermined, error.reason
        assert_equal 0, referral.reload.used_units
      end
    end

    test "record_authorized_usage! refuses expired usage on the as-of date" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_from: Date.new(2026, 6, 1),
          authorized_through: Date.new(2026, 6, 30),
          authorized_units: 5
        )
        error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
          referral.record_authorized_usage!(units: 1, on: Date.new(2026, 7, 1))
        end
        assert_equal :expired, error.reason
        referral.reload
        assert_equal 0, referral.used_units
        assert_equal 0, referral.used_amount_cents
      end
    end

    test "record_authorized_usage! refuses not_yet_valid usage on the as-of date" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_from: Date.new(2026, 6, 1),
          authorized_through: Date.new(2026, 6, 30),
          authorized_units: 5
        )
        error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
          referral.record_authorized_usage!(units: 1, on: Date.new(2026, 5, 15))
        end
        assert_equal :not_yet_valid, error.reason
        referral.reload
        assert_equal 0, referral.used_units
        assert_equal 0, referral.used_amount_cents
      end
    end

    test "record_authorized_usage! refuses units when authorized_units is undetermined" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: nil)
          error = assert_raises(PrcReferral::AuthorizationUsageRefused) { referral.record_authorized_usage!(units: 1) }
          assert_equal :units_undetermined, error.reason
          referral.reload
          assert_equal 0, referral.used_units
          assert_equal 0, referral.used_amount_cents
        end
      end
    end

    test "record_authorized_usage! refuses units above remaining" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: 2, used_units: 1)
          error = assert_raises(PrcReferral::AuthorizationUsageRefused) { referral.record_authorized_usage!(units: 2) }
          assert_equal :insufficient_units, error.reason
          assert_equal 1, referral.reload.used_units
        end
      end
    end

    test "record_authorized_usage! refuses amount when authorized_amount is undetermined" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_amount_cents: nil)
          draw = Money.from_cents(100, referral.currency_iso)
          error = assert_raises(PrcReferral::AuthorizationUsageRefused) { referral.record_authorized_usage!(units: 0, amount: draw) }
          assert_equal :amount_undetermined, error.reason
          referral.reload
          assert_equal 0, referral.used_units
          assert_equal 0, referral.used_amount_cents
        end
      end
    end

    test "record_authorized_usage! refuses zero amount with units when authorized_amount is undetermined" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_amount_cents: nil, authorized_units: 5)
          zero = Money.from_cents(0, referral.currency_iso)
          error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
            referral.record_authorized_usage!(units: 1, amount: zero)
          end
          assert_equal :amount_undetermined, error.reason
          referral.reload
          assert_equal 0, referral.used_units
        end
      end
    end

    test "record_authorized_usage! refuses amount above remaining" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(
            authorized_amount_cents: 5_000,
            used_amount_cents: 4_000
          )
          draw = Money.from_cents(2_000, referral.currency_iso)
          error = assert_raises(PrcReferral::AuthorizationUsageRefused) { referral.record_authorized_usage!(units: 0, amount: draw) }
          assert_equal :insufficient_amount, error.reason
          assert_equal 4_000, referral.reload.used_amount_cents
        end
      end
    end

    test "record_authorized_usage! is all-or-nothing when amount is refused" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(
            authorized_units: 5,
            used_units: 0,
            authorized_amount_cents: 1_000,
            used_amount_cents: 0
          )
          too_much = Money.from_cents(1_500, referral.currency_iso)
          error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
            referral.record_authorized_usage!(units: 1, amount: too_much)
          end
          assert_equal :insufficient_amount, error.reason
          referral.reload
          assert_equal 0, referral.used_units
          assert_equal 0, referral.used_amount_cents
        end
      end
    end

    test "record_authorized_usage! prefers not_authorized over expired and insufficient_units" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: 1, used_units: 1)
        referral.update_column(:status, "cancelled")
        referral.reload

        error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
          referral.record_authorized_usage!(units: 1, on: Date.new(2026, 7, 1))
        end
        assert_equal :not_authorized, error.reason
        referral.reload
        assert_equal 1, referral.used_units
        assert_equal 0, referral.used_amount_cents
      end
    end

    test "record_authorized_usage! prefers expired over insufficient_units and insufficient_amount" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_units: 2,
          used_units: 1,
          authorized_amount_cents: 5_000,
          used_amount_cents: 4_000
        )
        draw = Money.from_cents(2_000, referral.currency_iso)
        error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
          referral.record_authorized_usage!(units: 2, amount: draw, on: Date.new(2026, 7, 1))
        end
        assert_equal :expired, error.reason
        referral.reload
        assert_equal 1, referral.used_units
        assert_equal 4_000, referral.used_amount_cents
      end
    end

    test "record_authorized_usage! prefers validity_undetermined over insufficient_units" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_through: nil,
          authorized_units: 1,
          used_units: 1
        )
        error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
          referral.record_authorized_usage!(units: 1)
        end
        assert_equal :validity_undetermined, error.reason
        referral.reload
        assert_equal 1, referral.used_units
        assert_equal 0, referral.used_amount_cents
      end
    end

    test "record_authorized_usage! prefers insufficient_units over insufficient_amount" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(
            authorized_units: 2,
            used_units: 1,
            authorized_amount_cents: 5_000,
            used_amount_cents: 4_000
          )
          draw = Money.from_cents(2_000, referral.currency_iso)
          error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
            referral.record_authorized_usage!(units: 2, amount: draw)
          end
          assert_equal :insufficient_units, error.reason
          referral.reload
          assert_equal 1, referral.used_units
          assert_equal 4_000, referral.used_amount_cents
        end
      end
    end

    test "record_authorized_usage! prefers units_undetermined over insufficient_amount when units are requested" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(
            authorized_units: nil,
            authorized_amount_cents: 1_000,
            used_amount_cents: 0
          )
          draw = Money.from_cents(1_500, referral.currency_iso)
          error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
            referral.record_authorized_usage!(units: 1, amount: draw)
          end
          assert_equal :units_undetermined, error.reason
          referral.reload
          assert_equal 0, referral.used_units
          assert_equal 0, referral.used_amount_cents
        end
      end
    end

    # -- record_authorized_usage! argument errors --------------------------------

    test "record_authorized_usage! raises ArgumentError for non-integer units" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: 2)
          assert_raises(ArgumentError) { referral.record_authorized_usage!(units: 1.5) }
          assert_raises(ArgumentError) { referral.record_authorized_usage!(units: "2") }
        end
      end
    end

    test "record_authorized_usage! raises ArgumentError for negative units" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: 2)
          assert_raises(ArgumentError) { referral.record_authorized_usage!(units: -1) }
        end
      end
    end

    test "record_authorized_usage! raises ArgumentError when amount is not Money" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_amount_cents: 1_000)
          assert_raises(ArgumentError) { referral.record_authorized_usage!(units: 0, amount: 100) }
        end
      end
    end

    test "record_authorized_usage! raises ArgumentError for negative amount" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_amount_cents: 1_000)
          assert_raises(ArgumentError) do
            referral.record_authorized_usage!(units: 0, amount: Money.from_cents(-1, "USD"))
          end
        end
      end
    end

    test "record_authorized_usage! raises ArgumentError for amount in a different currency" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_amount_cents: 1_000, currency_iso: "USD")
          assert_raises(ArgumentError) do
            referral.record_authorized_usage!(units: 0, amount: Money.from_cents(100, "CAD"))
          end
        end
      end
    end

    test "record_authorized_usage! raises ArgumentError when nothing would be recorded" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: 2, authorized_amount_cents: 1_000)
          assert_raises(ArgumentError) { referral.record_authorized_usage!(units: 0) }
          assert_raises(ArgumentError) do
            referral.record_authorized_usage!(units: 0, amount: Money.from_cents(0, referral.currency_iso))
          end
        end
      end
    end

    test "record_authorized_usage! raises ArgumentError before refusal on expired referral" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(
            authorized_from: Date.new(2026, 6, 1),
            authorized_through: Date.new(2026, 6, 30),
            authorized_units: 2
          )
          assert_raises(ArgumentError) do
            referral.record_authorized_usage!(units: -1, on: Date.new(2026, 7, 1))
          end
        end
      end
    end

    test "record_authorized_usage! requires on to be a Date before locking the row" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_from: Date.new(2026, 6, 1),
          authorized_through: Date.new(2026, 6, 30),
          authorized_units: 5
        )
        [
          Time.new(2026, 5, 31, 20, 0, 0, "-05:00"),
          Time.zone.parse("2026-06-30 09:00"),
          DateTime.new(2026, 6, 15, 12, 0, 0),
          nil,
          "2026-06-15"
        ].each do |bad_on|
          assert_raises(ArgumentError) { referral.record_authorized_usage!(units: 1, on: bad_on) }
          referral.reload
          assert_equal 0, referral.used_units, "used_units changed for on=#{bad_on.inspect}"
          assert_equal 0, referral.used_amount_cents, "used_amount_cents changed for on=#{bad_on.inspect}"
        end
      end
    end

    test "expiration readers require on to be a Date when an argument is given" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_from: Date.new(2026, 6, 1),
          authorized_through: Date.new(2026, 6, 30)
        )
        bad_time = Time.new(2026, 6, 15, 12, 0, 0, "+00:00")

        assert_raises(ArgumentError) { referral.authorization_validity(bad_time) }
        assert_raises(ArgumentError) { referral.expired?(bad_time) }
        assert_raises(ArgumentError) { referral.days_until_expiration(bad_time) }
        assert_raises(ArgumentError) { referral.authorization_validity(nil) }
        assert_raises(ArgumentError) { referral.expired?(nil) }
        assert_raises(ArgumentError) { referral.days_until_expiration(nil) }
      end
    end

    test "record_authorized_usage! does not leave in-memory counters ahead of the database when save fails" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: 5)
          db_units = referral.reload.used_units
          db_amount = referral.used_amount_cents

          referral.define_singleton_method(:save!) do
            raise ActiveRecord::StatementInvalid, "simulated persistence failure"
          end

          assert_raises(ActiveRecord::StatementInvalid) { referral.record_authorized_usage!(units: 1) }

          assert_equal db_units, referral.used_units
          assert_equal db_amount, referral.used_amount_cents
          refute referral.used_units_changed?
          refute referral.used_amount_cents_changed?
        end
      end
    end

    test "record_authorized_usage! leaves in-memory used_units aligned with the database after caller rollback" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: 5)
          db_units = referral.reload.used_units

          PrcReferral.transaction do
            referral.record_authorized_usage!(units: 1)
            raise ActiveRecord::Rollback
          end

          assert_equal db_units, PrcReferral.find(referral.id).used_units
          assert_equal db_units, referral.used_units
        end
      end
    end

    test "record_authorized_usage! keeps outer unit draw when an inner savepoint rolls back" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          r = scoped_authorized_referral(authorized_units: 5, used_units: 0)
          PrcReferral.transaction(requires_new: true) do
            r.record_authorized_usage!(units: 1)
            PrcReferral.transaction(requires_new: true) do
              r.record_authorized_usage!(units: 1)
              raise ActiveRecord::Rollback
            end
          end

          assert_equal 1, PrcReferral.find(r.id).used_units
          assert_equal 1, r.used_units
          assert_equal 4, r.remaining_units
        end
      end
    end

    test "record_authorized_usage! keeps outer amount draw when an inner savepoint rolls back" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          r = scoped_authorized_referral(
            authorized_units: 10,
            authorized_amount_cents: 10_000,
            used_amount_cents: 0
          )
          currency = r.currency_iso
          PrcReferral.transaction(requires_new: true) do
            r.record_authorized_usage!(units: 0, amount: Money.from_cents(2_000, currency))
            PrcReferral.transaction(requires_new: true) do
              r.record_authorized_usage!(units: 0, amount: Money.from_cents(3_000, currency))
              raise ActiveRecord::Rollback
            end
          end

          assert_equal 2_000, PrcReferral.find(r.id).used_amount_cents
          assert_equal 2_000, r.used_amount_cents
        end
      end
    end

    test "record_authorized_usage! aligns two in-memory copies with the database after savepoint rollback" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          r = scoped_authorized_referral(authorized_units: 5, used_units: 0)
          row_a = row_b = nil
          PrcReferral.transaction(requires_new: true) do
            row_a = PrcReferral.find(r.id)
            row_b = PrcReferral.find(r.id)
            row_a.record_authorized_usage!(units: 1)
            row_b.record_authorized_usage!(units: 1)
            raise ActiveRecord::Rollback
          end

          db_units = PrcReferral.find(r.id).used_units
          assert_equal db_units, row_a.used_units
          assert_equal db_units, row_b.used_units
        end
      end
    end

    test "record_authorized_usage! succeeds on retry after savepoint rollback on the same object" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          r = scoped_authorized_referral(authorized_units: 5, used_units: 0)
          PrcReferral.transaction(requires_new: true) do
            r.record_authorized_usage!(units: 1)
            raise ActiveRecord::Rollback
          end

          r.record_authorized_usage!(units: 1)
          assert_equal 1, PrcReferral.find(r.id).used_units
          assert_equal 1, r.used_units
        end
      end
    end

    test "record_authorized_usage! raises ArgumentError for an unsaved authorized referral" do
      with_tenant(TENANT) do
        kase = Case.create!(patient_identifier: "pt_authscope_unsaved", facility_identifier: FACILITY)
        referral = PrcReferral.new(
          case: kase,
          referral_identifier: "ref-authscope-unsaved",
          facility_identifier: FACILITY,
          estimated_cost: 5_000,
          status: "authorized",
          authorized_from: Date.new(2026, 6, 1),
          authorized_through: Date.new(2026, 6, 30),
          authorized_units: 5,
          used_units: 0,
          authorized_amount_cents: 100_000,
          used_amount_cents: 0,
          authorization_type: "prospective"
        )
        assert referral.new_record?

        assert_raises(ArgumentError) { referral.record_authorized_usage!(units: 1) }
        assert_nil PrcReferral.find_by(referral_identifier: "ref-authscope-unsaved")
      end
    end

    test "used_units rejects negative nil and non-integer strings at validation" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral

        referral.used_units = -1
        refute referral.valid?
        assert referral.errors[:used_units].present?

        referral.assign_attributes(used_units: 0)
        referral.used_units = nil
        refute referral.valid?
        assert referral.errors[:used_units].present?

        referral.assign_attributes(used_units: 0)
        referral.used_units = "3abc"
        refute referral.valid?
        assert referral.errors[:used_units].present?
      end
    end

    test "used_amount_cents rejects negative values at validation" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.used_amount_cents = -1
        refute referral.valid?
        assert referral.errors[:used_amount].present? || referral.errors[:used_amount_cents].present?
      end
    end

    test "authorized_amount_cents rejects fractional assignment without truncating" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.authorized_amount_cents = 100.9
        refute referral.valid?
        refute_equal 100, referral.authorized_amount_cents
        assert referral.errors[:authorized_amount].present? || referral.errors[:authorized_amount_cents].present?
      end
    end

    test "authorized_amount_cents rejects values above signed bigint maximum" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.authorized_amount_cents = 2**63
        assert_nothing_raised { refute referral.valid? }
        assert referral.errors[:authorized_amount_cents].present? || referral.errors[:authorized_amount].present?

        referral.assign_attributes(authorized_amount_cents: 9_223_372_036_854_775_807)
        assert referral.valid?, referral.errors.full_messages.join(", ")
      end
    end

    test "authorized_units rejects values outside the four-byte integer range" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.authorized_units = 3_000_000_000
        refute referral.valid?
        assert referral.errors[:authorized_units].present?
      end
    end

    test "authorization dates accept only Date or strict YYYY-MM-DD strings" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral

        referral.authorized_through = "2026-06-15"
        assert referral.valid?, referral.errors.full_messages.join(", ")

        referral.authorized_through = Date.new(2026, 6, 15)
        assert referral.valid?, referral.errors.full_messages.join(", ")

        referral.authorized_through = "01/02/26"
        refute referral.valid?
        assert referral.errors[:authorized_through].present?

        referral.assign_attributes(authorized_through: Date.new(2026, 6, 15))
        referral.authorized_through = 20_260_601
        refute referral.valid?
        assert referral.errors[:authorized_through].present?

        referral.assign_attributes(authorized_through: Date.new(2026, 6, 15))
        referral.authorized_through = false
        refute referral.valid?
        assert referral.errors[:authorized_through].present?
      end
    end

    test "authorization date multiparameter assignment rejects impossible dates without rollover" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral
        referral.assign_attributes(
          "authorized_through(1i)" => "2026",
          "authorized_through(2i)" => "2",
          "authorized_through(3i)" => "31"
        )
        refute referral.valid?
        assert referral.errors[:authorized_through].present?
        refute_equal Date.new(2026, 3, 2), referral.authorized_through
        refute_equal Date.new(2026, 3, 3), referral.authorized_through
      end
    end

    test "authorization dates outside years 0001 through 9999 are rejected on assignment" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral

        referral.authorized_through = Date.new(10_000, 1, 1)
        refute referral.valid?
        assert referral.errors[:authorized_through].present?

        referral.assign_attributes(
          authorized_from: Date.new(2026, 6, 1),
          authorized_through: Date.new(2026, 6, 30)
        )
        referral.authorized_from = Date.new(0, 1, 1)
        refute referral.valid?
        assert referral.errors[:authorized_from].present?

        referral.assign_attributes(
          authorized_from: Date.new(2026, 6, 1),
          authorized_through: Date.new(9_999, 12, 31)
        )
        assert referral.valid?, referral.errors.full_messages.join(", ")
      end
    end

    test "garbage cap and usage counter assignments are invalid and do not persist" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: 5, authorized_amount_cents: 100_000)

        [
          [ :authorized_units, Float::INFINITY, 5 ],
          [ :authorized_units, Float::NAN, 5 ],
          [ :authorized_units, [ 5 ], 5 ],
          [ :authorized_units, false, 5 ],
          [ :authorized_amount_cents, Float::INFINITY, 100_000 ],
          [ :authorized_amount_cents, Float::NAN, 100_000 ],
          [ :authorized_amount_cents, [ 5 ], 100_000 ],
          [ :authorized_amount_cents, false, 100_000 ],
          [ :used_units, false, 0 ],
          [ :used_amount_cents, false, 0 ],
          [ :used_amount_cents, Float::INFINITY, 0 ]
        ].each do |attr, value, expected_db|
          assert_garbage_assignment_rejected(referral, attr, value, expected_db)
        end
      end
    end

    test "record_authorized_usage! rollback restore does not mask the caller error when the referral is destroyed" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          r = scoped_authorized_referral(authorized_units: 5, used_units: 0)

          error = assert_raises(IOError) do
            PrcReferral.transaction(requires_new: true) do
              r.record_authorized_usage!(units: 1)
              destroy_referral_for_usage_rollback!(r)
              raise IOError, "original failure"
            end
          end

          assert_equal "original failure", error.message
        end
      end
    end

    test "record_authorized_usage! rollback restore aligns surviving referral counters after ActiveRecord::Rollback" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          r = scoped_authorized_referral(authorized_units: 5, used_units: 0)
          s = scoped_authorized_referral(authorized_units: 5, used_units: 0)

          assert_nothing_raised do
            PrcReferral.transaction(requires_new: true) do
              s.record_authorized_usage!(units: 1)
              r.record_authorized_usage!(units: 1)
              destroy_referral_for_usage_rollback!(r)
              raise ActiveRecord::Rollback
            end
          end

          db_units = PrcReferral.find(s.id).used_units
          assert_equal 0, db_units
          assert_equal db_units, s.reload.used_units
        end
      end
    end

    # -- money setter parsing (issue #211 finding 1) ----------------------------

    test "authorized_amount setter rejects unparseable money strings without persisting" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 100_000)

        %w[12abc abc 1,5 1,000 12.345 1e3].each do |value|
          assert_rejected_money_assignment(referral, :authorized_amount, value, 100_000)
        end

        [ " 12 ", "$12", "--1", 12.5, 0.1, BigDecimal("12.345"),
          Float::INFINITY, Float::NAN, true, [ 12 ] ].each do |value|
          assert_rejected_money_assignment(referral, :authorized_amount, value, 100_000)
        end
      end
    end

    test "used_amount setter rejects unparseable money strings without persisting" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 100_000, used_amount_cents: 0)

        %w[12abc abc 1,5 1,000 12.345 1e3].each do |value|
          assert_rejected_money_assignment(referral, :used_amount, value, 0)
        end

        [ " 12 ", "$12", "--1", 12.5, 0.1, BigDecimal("12.345"),
          Float::INFINITY, Float::NAN, true, [ 12 ] ].each do |value|
          assert_rejected_money_assignment(referral, :used_amount, value, 0)
        end
      end
    end

    test "authorized_amount setter accepts well-formed monetary input as integer cents" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: nil)

        [
          [ "12", 1_200 ],
          [ "12.5", 1_250 ],
          [ "12.50", 1_250 ],
          [ "0", 0 ],
          [ 12, 1_200 ],
          [ BigDecimal("12.34"), 1_234 ],
          [ Money.from_cents(1_234, "USD"), 1_234 ]
        ].each do |value, expected_cents|
          assert_accepted_money_assignment(referral, :authorized_amount, value, expected_cents)
        end
      end
    end

    test "used_amount setter accepts well-formed monetary input as integer cents" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 100_000, used_amount_cents: 0)

        [
          [ "12", 1_200 ],
          [ "12.5", 1_250 ],
          [ "12.50", 1_250 ],
          [ "0", 0 ],
          [ 12, 1_200 ],
          [ BigDecimal("12.34"), 1_234 ],
          [ Money.from_cents(1_234, "USD"), 1_234 ]
        ].each do |value, expected_cents|
          assert_accepted_money_assignment(referral, :used_amount, value, expected_cents)
        end
      end
    end

    test "nil and blank authorized_amount leave the cap unset and valid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 5_000)
        referral.authorized_amount = nil
        assert referral.valid?, referral.errors.full_messages.join(", ")
        assert_nil referral.authorized_amount_cents

        referral.reload
        referral.authorized_amount = ""
        assert referral.valid?, referral.errors.full_messages.join(", ")
        assert_nil referral.authorized_amount_cents
      end
    end

    test "amount draw is undetermined when authorized_amount cap is nil after blank assignment" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_amount_cents: nil, authorized_units: 5)
          referral.authorized_amount = ""
          assert referral.valid?

          error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
            referral.record_authorized_usage!(
              units: 0,
              amount: Money.from_cents(100, "USD"),
              on: Date.new(2026, 6, 15)
            )
          end
          assert_equal :amount_undetermined, error.reason
        end
      end
    end

    test "negative authorized_amount string is invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 1_000)

        [ "-1", -1 ].each do |value|
          assert_rejected_money_assignment(referral, :authorized_amount, value, 1_000)
        end
      end
    end

    test "negative used_amount string is invalid" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 100_000, used_amount_cents: 0)

        [ "-1", -1 ].each do |value|
          assert_rejected_money_assignment(referral, :used_amount, value, 0)
        end
      end
    end

    test "garbage authorized_amount assignment does not let a draw succeed against a mis-parsed cap" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_amount_cents: 1_000)
          referral.authorized_amount = "12abc"
          refute referral.save
          referral.reload

          error = assert_raises(PrcReferral::AuthorizationUsageRefused) do
            referral.record_authorized_usage!(
              units: 0,
              amount: Money.from_cents(1_200, "USD"),
              on: Date.new(2026, 6, 15)
            )
          end
          assert_equal :insufficient_amount, error.reason
        end
      end
    end

    test "assigning authorized_amount_cents after a rejected money setter clears the bad input" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 100_000)
        referral.authorized_amount = "12abc"
        refute referral.valid?

        referral.authorized_amount_cents = 500
        assert referral.valid?, referral.errors.full_messages.join(", ")
        assert_equal 500, referral.authorized_amount_cents
      end
    end

    test "a later valid authorized_amount assignment works after a successful save" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 100_000)
        referral.authorized_amount = Money.from_cents(1_000, "USD")
        assert referral.save

        referral.authorized_amount = "20"
        assert referral.valid?, referral.errors.full_messages.join(", ")
        assert_equal 2_000, referral.authorized_amount_cents
      end
    end

    # -- strict money setters: final currency_iso (issue #211 round 2, finding A) -

    test "new referral authorized_amount string respects final JPY currency not pre-assignment USD parse" do
      with_tenant(TENANT) do
        referral = new_scope_referral(authorized_amount: "1250", currency_iso: "JPY")
        assert_amount_respects_final_currency(
          referral,
          money_attr: :authorized_amount,
          inflated_cents: 125_000,
          expected_cents: 1_250
        )
      end
    end

    test "new referral authorized_amount integer respects final JPY currency not pre-assignment USD parse" do
      with_tenant(TENANT) do
        referral = new_scope_referral(authorized_amount: 1_250, currency_iso: "JPY")
        assert_amount_respects_final_currency(
          referral,
          money_attr: :authorized_amount,
          inflated_cents: 125_000,
          expected_cents: 1_250
        )
      end
    end

    test "new referral used_amount respects final JPY currency not pre-assignment USD parse" do
      with_tenant(TENANT) do
        referral = new_scope_referral(
          currency_iso: "JPY",
          authorized_amount_cents: 1_000_000,
          used_amount_cents: 0
        )
        referral.used_amount = "1250"
        assert_amount_respects_final_currency(
          referral,
          money_attr: :used_amount,
          inflated_cents: 125_000,
          expected_cents: 1_250
        )

        referral = new_scope_referral(
          currency_iso: "JPY",
          authorized_amount_cents: 1_000_000,
          used_amount_cents: 0
        )
        referral.used_amount = 1_250
        assert_amount_respects_final_currency(
          referral,
          money_attr: :used_amount,
          inflated_cents: 125_000,
          expected_cents: 1_250
        )
      end
    end

    test "authorized_amount assigned before currency_iso must not keep USD-inflated cents for JPY" do
      with_tenant(TENANT) do
        referral = new_scope_referral(authorized_amount: "12")
        referral.currency_iso = "JPY"
        assert_amount_respects_final_currency(
          referral,
          money_attr: :authorized_amount,
          inflated_cents: 1_200,
          expected_cents: 12
        )
      end
    end

    test "new referral with currency_iso before authorized_amount keeps JPY cents" do
      with_tenant(TENANT) do
        referral = new_scope_referral(currency_iso: "JPY", authorized_amount: "1250")
        assert referral.valid?, referral.errors.full_messages.join(", ")
        assert_equal 1_250, referral.authorized_amount_cents
        assert_equal "JPY", referral.currency_iso
      end
    end

    # -- strict money setters: cross-currency Money (issue #211 round 2, finding B) --

    test "cross-currency authorized_amount Money on new USD referral does not rewrite currency_iso" do
      with_tenant(TENANT) do
        referral = new_scope_referral(estimated_cost: 5_000)
        assert_equal "USD", referral.currency_iso
        assert_equal 500_000, referral.estimated_cost_cents

        referral.authorized_amount = Money.from_cents(1_000, "JPY")
        assert_equal "USD", referral.currency_iso
        assert_equal 500_000, referral.estimated_cost_cents
        refute referral.valid?
        assert referral.errors[:authorized_amount].present?
        refute referral.save
        assert_nil PrcReferral.find_by(referral_identifier: referral.referral_identifier)
      end
    end

    test "cross-currency used_amount Money on new USD referral does not rewrite currency_iso" do
      with_tenant(TENANT) do
        referral = new_scope_referral(estimated_cost: 5_000)
        assert_equal "USD", referral.currency_iso

        referral.used_amount = Money.from_cents(5, "JPY")
        assert_equal "USD", referral.currency_iso
        refute referral.valid?
        assert referral.errors[:used_amount].present?
        refute referral.save
      end
    end

    test "matching-currency authorized_amount Money on new JPY referral is accepted" do
      with_tenant(TENANT) do
        referral = new_scope_referral(currency_iso: "JPY")
        referral.authorized_amount = Money.from_cents(1_000, "JPY")
        assert referral.valid?, referral.errors.full_messages.join(", ")
        assert_equal 1_000, referral.authorized_amount_cents
        assert_equal "JPY", referral.currency_iso
      end
    end

    test "cross-currency authorized_amount Money on persisted USD referral leaves database unchanged" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_amount_cents: 100_000)
        expected_currency = referral.currency_iso
        expected_cents = referral.authorized_amount_cents

        referral.authorized_amount = Money.from_cents(50_000, "EUR")
        refute referral.save
        referral.reload
        assert_equal expected_currency, referral.currency_iso
        assert_equal expected_cents, referral.authorized_amount_cents
      end
    end

    # -- balance readers with non-integer in memory (issue #211 finding 2) ----

    NON_INTEGER_COUNTER_INPUTS = [
      "12abc",
      Float::INFINITY,
      Float::NAN,
      1.5,
      [ 5 ],
      true
    ].freeze

    test "remaining_units does not raise when authorized_units is a non-integer in memory" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: 10, used_units: 0)

        NON_INTEGER_COUNTER_INPUTS.each do |value|
          referral.reload
          referral.authorized_units = value
          assert_nothing_raised { assert_nil referral.remaining_units }
          refute referral.units_exhausted?
        end
      end
    end

    test "remaining_units does not raise when used_units is a non-integer in memory" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(authorized_units: 10, used_units: 0)

        NON_INTEGER_COUNTER_INPUTS.each do |value|
          referral.reload
          referral.used_units = value
          assert_nothing_raised { assert_nil referral.remaining_units }
          refute referral.units_exhausted?
        end
      end
    end

    test "remaining_amount does not raise when authorized_amount_cents is non-integer in memory" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_amount_cents: 100_000,
          used_amount_cents: 0
        )

        NON_INTEGER_COUNTER_INPUTS.each do |value|
          referral.reload
          referral.authorized_amount_cents = value
          assert_nothing_raised { assert_nil referral.remaining_amount }
        end
      end
    end

    test "remaining_amount does not raise when used_amount_cents is non-integer in memory" do
      with_tenant(TENANT) do
        referral = scoped_authorized_referral(
          authorized_amount_cents: 100_000,
          used_amount_cents: 0
        )

        NON_INTEGER_COUNTER_INPUTS.each do |value|
          referral.reload
          referral.used_amount_cents = value
          assert_nothing_raised { assert_nil referral.remaining_amount }
        end
      end
    end

    test "record_authorized_usage! does not succeed while unit counters have non-integer unsaved changes" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2026-06-15 12:00:00 UTC") do
          referral = scoped_authorized_referral(authorized_units: 5, used_units: 0)
          referral.authorized_units = "12abc"

          assert_raises(RuntimeError, PrcReferral::AuthorizationUsageRefused) do
            referral.record_authorized_usage!(units: 1)
          end
          assert_equal 0, PrcReferral.find(referral.id).used_units
        end
      end
    end

    private

    def scoped_authorized_referral(**attrs)
      referral = referral_in(:authorized)
      currency = attrs.delete(:currency_iso)
      referral.currency_iso = currency if currency

      defaults = {
        authorized_from: Date.new(2026, 6, 1),
        authorized_through: Date.new(2026, 6, 30),
        authorized_units: 10,
        used_units: 0,
        authorized_amount_cents: 100_000,
        used_amount_cents: 0,
        authorization_type: "prospective"
      }
      referral.assign_attributes(defaults.merge(attrs))
      referral.save!
      referral
    end

    def assert_db_check_violation
      raised = assert_raises(ActiveRecord::StatementInvalid) do
        PrcReferral.transaction(requires_new: true) { yield }
      end
      assert_match(/check constraint|violates check constraint/i, raised.message)
    end

    def assert_garbage_assignment_rejected(referral, attr, value, expected_db)
      referral.reload
      referral.public_send(:"#{attr}=", value)
      assert_nothing_raised { refute referral.valid?, "expected #{attr}=#{value.inspect} to be invalid" }
      assert_attribute_error_for_garbage(referral, attr)

      referral.reload
      refute referral.update(attr => value)
      referral.reload
      assert_equal expected_db, referral.public_send(attr),
                   "database #{attr} changed after update(#{attr}: #{value.inspect})"
    end

    def assert_attribute_error_for_garbage(referral, attr)
      case attr
      when :authorized_amount_cents
        assert referral.errors[:authorized_amount].present? || referral.errors[:authorized_amount_cents].present?
      when :used_amount_cents
        assert referral.errors[:used_amount].present? || referral.errors[:used_amount_cents].present?
      else
        assert referral.errors[attr].present?
      end
    end

    def destroy_referral_for_usage_rollback!(referral)
      referral.eligibility_checklist&.destroy!
      referral.alternate_resource_checks.destroy_all
      rid = referral.id
      ReferralStatusSync.unscoped.where(prc_referral_id: rid).delete_all
      ReferralFulfilmentReport.unscoped.where(prc_referral_id: rid).delete_all
      ReferralContactAttempt.unscoped.where(prc_referral_id: rid).delete_all
      referral.destroy!
    end

    def assert_rejected_money_assignment(referral, money_attr, value, expected_db_cents)
      cents_attr = money_attr == :authorized_amount ? :authorized_amount_cents : :used_amount_cents
      referral.reload
      referral.public_send(:"#{money_attr}=", value)
      refute referral.valid?, "expected #{money_attr}=#{value.inspect} to be invalid"
      assert referral.errors[money_attr].present?, referral.errors.full_messages.join(", ")

      referral.reload
      referral.public_send(:"#{money_attr}=", value)
      refute referral.save
      referral.reload
      assert_equal expected_db_cents, referral.public_send(cents_attr),
                   "database #{cents_attr} changed after #{money_attr}=#{value.inspect}"
    end

    def assert_accepted_money_assignment(referral, money_attr, value, expected_cents)
      cents_attr = money_attr == :authorized_amount ? :authorized_amount_cents : :used_amount_cents
      referral.reload
      referral.public_send(:"#{money_attr}=", value)
      assert referral.valid?, "#{money_attr}=#{value.inspect}: #{referral.errors.full_messages.join(', ')}"
      assert_equal expected_cents, referral.public_send(cents_attr)
    end

    def new_scope_referral(**attrs)
      kase = Case.create!(patient_identifier: "pt_authscope", facility_identifier: FACILITY)
      defaults = {
        case: kase,
        referral_identifier: "ref-authscope-#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY,
        estimated_cost: 5_000
      }
      PrcReferral.new(defaults.merge(attrs))
    end

    def assert_amount_respects_final_currency(referral, money_attr:, inflated_cents:, expected_cents:)
      cents_attr = money_attr == :authorized_amount ? :authorized_amount_cents : :used_amount_cents
      actual_cents = referral.public_send(cents_attr)

      if referral.valid?
        assert_equal expected_cents, actual_cents
      else
        assert referral.errors[money_attr].present?, referral.errors.full_messages.join(", ")
      end

      identifier = referral.referral_identifier
      referral.save
      persisted = PrcReferral.find_by(referral_identifier: identifier)
      if persisted
        persisted_cents = persisted.public_send(cents_attr)
        refute_equal inflated_cents, persisted_cents,
                     "save persisted inflated #{cents_attr}"
        assert_equal expected_cents, persisted_cents
      end
    end

    def create_referral
      kase = Case.create!(patient_identifier: "pt_authscope", facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "ref-authscope-#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY,
        estimated_cost: 5_000
      )
    end

    def referral_in(target)
      r = create_referral
      seed_adapter(r)
      return r if target == :draft

      r.submit!
      return r if target == :submitted

      r.begin_eligibility_review!
      return r if target == :eligibility_review

      complete_non_approval_checklist!(r)
      r.request_management_approval!
      return r if target == :management_approval

      r.pending_approval_by = "pr_mgr_auth"
      r.approve_management!
      return r if target == :alternate_resource_review

      exhaust_alternate_resources!(r)
      r.verify_alternate_resources!
      return r if target == :priority_assignment

      case target
      when :authorized
        exhaust_alternate_resources!(r)
        r.complete_priority_assignment!
        r
      else
        raise ArgumentError, "unknown target state: #{target}"
      end
    end

    def complete_non_approval_checklist!(referral)
      checklist = referral.eligibility_checklist || referral.create_eligibility_checklist!(
        tenant_identifier: referral.tenant_identifier,
        facility_identifier: referral.facility_identifier
      )

      checklist.verify_item!(:application_complete, by: "clerk_auth")
      checklist.verify_item!(:identity_verified, source: "manual")
      checklist.verify_item!(:insurance_verified, source: "manual")
      checklist.verify_item!(:residency_verified, source: "manual")
      checklist.verify_item!(:enrollment_verified, source: "manual")
      checklist.verify_item!(:clinical_necessity_documented, source: "manual")
    end

    def seed_adapter(referral)
      Corvid.adapter.add_referral(
        referral.referral_identifier,
        patient_identifier: "pt_authscope",
        status: "pending",
        estimated_cost: 5_000,
        emergent: false,
        urgent: false,
        chs_approval_status: "P",
        service_requested: "TEST"
      )
    end
  end
end
