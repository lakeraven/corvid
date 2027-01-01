# frozen_string_literal: true

require "minitest/autorun"
require "date"
require "money"
require "corvid/claims/inbound_claim_line"

class Corvid::Claims::InboundClaimLineTest < Minitest::Test
  SERVICE_FROM = Date.new(2001, 3, 17)
  SERVICE_TO = Date.new(2001, 3, 17)
  BILLED = Money.new(12_500, "USD")

  def build(**overrides)
    defaults = {
      line_number: 1,
      procedure_code: "99213",
      units: 1,
      service_date_from: SERVICE_FROM,
      service_date_to: SERVICE_TO,
      billed_amount: BILLED
    }
    Corvid::Claims::InboundClaimLine.new(**defaults.merge(overrides))
  end

  def test_billed_amount_must_be_money
    error = assert_raises(ArgumentError) { build(billed_amount: 100) }
    refute_match(/100/, error.message)
  end

  def test_service_date_to_must_not_precede_from
    assert_raises(ArgumentError) do
      build(service_date_from: SERVICE_TO, service_date_to: SERVICE_FROM - 1)
    end
  end

  def test_procedure_or_revenue_code_required
    assert_raises(ArgumentError) { build(procedure_code: nil, revenue_code: nil) }
  end

  def test_rendering_clinician_token_must_match_vault_shape
    bad_token = "not-a-vault-token"
    error = assert_raises(ArgumentError) { build(rendering_clinician_token: bad_token) }
    refute_includes error.message, bad_token
  end
end