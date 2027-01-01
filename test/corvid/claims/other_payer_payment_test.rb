# frozen_string_literal: true

require "minitest/autorun"
require "money"
require "corvid/claims/other_payer_payment"

class Corvid::Claims::OtherPayerPaymentTest < Minitest::Test
  PAYER_TOKEN = "py_01SYNTHET1C000000000000001"

  def test_paid_amount_rejects_negative_money
    assert_raises(ArgumentError) do
      Corvid::Claims::OtherPayerPayment.new(
        payer_token: PAYER_TOKEN,
        paid_amount: Money.new(-100, "USD")
      )
    end
  end

  def test_paid_amount_allows_zero_and_nil
    nil_payment = Corvid::Claims::OtherPayerPayment.new(payer_token: PAYER_TOKEN, paid_amount: nil)
    assert_nil nil_payment.paid_amount

    zero_payment = Corvid::Claims::OtherPayerPayment.new(
      payer_token: PAYER_TOKEN,
      paid_amount: Money.new(0, "USD")
    )
    assert_equal Money.new(0, "USD"), zero_payment.paid_amount
  end
end
