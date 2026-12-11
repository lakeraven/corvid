# frozen_string_literal: true

require "test_helper"

class Corvid::Billing::ClaimStatusReportTest < ActiveSupport::TestCase
  ALLOWED = %w[pending accepted rejected paid denied].freeze

  test "found builds report with readers" do
    paid_on = Date.new(2025, 6, 1)
    report = Corvid::Billing::ClaimStatusReport.found(
      status: "paid",
      paid_amount_cents: 12_000,
      adjustment_amount_cents: 3_000,
      paid_date: paid_on,
      reason: "syn_adj"
    )

    assert report.found?
    refute report.not_found?
    refute report.unavailable?
    assert_equal "paid", report.status
    assert_equal 12_000, report.paid_amount_cents
    assert_equal 3_000, report.adjustment_amount_cents
    assert_equal paid_on, report.paid_date
    assert_equal "syn_adj", report.reason
  end

  test "found accepts each allowed status" do
    ALLOWED.each do |status|
      report = Corvid::Billing::ClaimStatusReport.found(status: status)
      assert report.found?, "expected #{status} to be valid"
      assert_equal status, report.status
    end
  end

  test "not_found and unavailable are distinct sentinels" do
    nf = Corvid::Billing::ClaimStatusReport.not_found
    un = Corvid::Billing::ClaimStatusReport.unavailable

    assert nf.not_found?
    refute nf.found?

    assert un.unavailable?
    refute un.found?
  end

  test "found rejects submitted status" do
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(status: "submitted")
    end
  end

  test "found rejects blank status" do
    assert_raises(ArgumentError) { Corvid::Billing::ClaimStatusReport.found(status: nil) }
    assert_raises(ArgumentError) { Corvid::Billing::ClaimStatusReport.found(status: "") }
    assert_raises(ArgumentError) { Corvid::Billing::ClaimStatusReport.found(status: "   ") }
  end

  test "found rejects unknown status strings" do
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(status: "unknown_queue")
    end
  end

  test "amounts must be integer cents greater than or equal to zero or nil" do
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(status: "paid", paid_amount_cents: -1)
    end
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(status: "paid", adjustment_amount_cents: -50)
    end
  end

  test "amounts reject float BigDecimal and string money" do
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(status: "paid", paid_amount_cents: 12.0)
    end
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(status: "paid", paid_amount_cents: BigDecimal("1200"))
    end
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(status: "paid", paid_amount_cents: "12000")
    end
  end

  test "paid_date rejects non-date strings" do
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(
        status: "paid",
        paid_amount_cents: 1,
        paid_date: "not-a-date"
      )
    end
  end

  test "paid_date rejects Time and Integer values" do
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(
        status: "paid",
        paid_amount_cents: 1,
        paid_date: Time.zone.parse("2025-06-01 12:00:00 UTC")
      )
    end
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(
        status: "paid",
        paid_amount_cents: 1,
        paid_date: 20_250_601
      )
    end
  end

  test "paid_date accepts Date and nil" do
    paid_on = Date.new(2025, 6, 1)
    with_nil = Corvid::Billing::ClaimStatusReport.found(
      status: "paid",
      paid_amount_cents: 1,
      paid_date: nil
    )
    with_date = Corvid::Billing::ClaimStatusReport.found(
      status: "paid",
      paid_amount_cents: 1,
      paid_date: paid_on
    )

    assert_nil with_nil.paid_date
    assert_equal paid_on, with_date.paid_date
  end

  class FakeIntegerCents < Object
    def is_a?(klass)
      klass == Integer || super
    end

    def kind_of?(klass)
      klass == Integer || super
    end

    def positive?
      true
    end

    def negative?
      false
    end

    def to_i
      0
    end

    def >(_other)
      false
    end

    def <(_other)
      false
    end
  end

  class FakeDate < Object
    def instance_of?(klass)
      klass == Date || super
    end

    def is_a?(klass)
      klass == Date || super
    end

    def kind_of?(klass)
      klass == Date || super
    end

    def ==(_other)
      true
    end

    def to_date
      Date.new(2031, 1, 1)
    end
  end

  class FakeStringPaidStatus < Object
    def is_a?(klass)
      klass == String || super
    end

    def kind_of?(klass)
      klass == String || super
    end

    def instance_of?(klass)
      klass == String || super
    end

    def to_str
      "paid"
    end

    def ==(other)
      other == "paid"
    end

    def strip
      "paid"
    end

    def empty?
      false
    end
  end

  test "found rejects fake Integer paid_amount_cents" do
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(
        status: "paid",
        paid_amount_cents: FakeIntegerCents.new
      )
    end
  end

  test "found rejects fake Integer adjustment_amount_cents" do
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(
        status: "paid",
        paid_amount_cents: 1,
        adjustment_amount_cents: FakeIntegerCents.new
      )
    end
  end

  test "found rejects fake Date paid_date" do
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(
        status: "paid",
        paid_amount_cents: 1,
        paid_date: FakeDate.new
      )
    end
  end

  test "found rejects fake String status that overrides type checks" do
    assert_raises(ArgumentError) do
      Corvid::Billing::ClaimStatusReport.found(status: FakeStringPaidStatus.new)
    end
  end
end
