# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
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

  def test_place_of_service_defaults_nil
    assert_nil build.place_of_service
  end

  def test_place_of_service_shape_enforced_without_echoing_rejected_value
    rejected = "999"
    error = assert_raises(ArgumentError) { build(place_of_service: rejected) }
    refute_includes error.message, rejected
    assert build(place_of_service: "11")
  end

  def test_procedure_code_accepts_cpt_hcpcs_shapes
    assert build(procedure_code: "99213")
    assert build(procedure_code: "J1100")
    assert build(procedure_code: "0001U")
  end

  def test_procedure_code_rejects_invalid_shapes_without_echoing
    %w[SMITH ABCDE].each do |rejected|
      error = assert_raises(ArgumentError) { build(procedure_code: rejected) }
      refute_includes error.message, rejected
    end
  end

  def test_procedure_code_and_modifiers_are_frozen_and_isolated_from_caller_mutation
    procedure_code = +"99213"
    modifier = +"25"
    line = build(procedure_code: procedure_code, modifiers: [ modifier ])

    assert_predicate line.procedure_code, :frozen?
    assert_predicate line.modifiers, :frozen?
    assert_predicate line.modifiers.first, :frozen?

    procedure_code << "x"
    modifier.replace("99")

    assert_equal "99213", line.procedure_code
    assert_equal "25", line.modifiers.first
  end

  def test_revenue_code_shape_enforced_without_echoing_rejected_value
    rejected = "ABCD"
    error = assert_raises(ArgumentError) { build(procedure_code: nil, revenue_code: rejected) }
    refute_includes error.message, rejected
    assert build(procedure_code: nil, revenue_code: "0450")
  end

  def test_modifier_shape_enforced_without_echoing_rejected_value
    rejected = "BAD"
    error = assert_raises(ArgumentError) { build(modifiers: [ rejected ]) }
    refute_includes error.message, rejected
    assert build(modifiers: [ "25" ])
  end

  def test_units_accepts_positive_integer_and_big_decimal
    assert build(units: 1)
    assert build(units: BigDecimal("1.5"))
  end

  def test_units_rejects_zero_negative_float_and_string_without_echoing_value
    assert_raises(ArgumentError) { build(units: 0) }
    assert_raises(ArgumentError) { build(units: -1) }
    rejected = "2.5"
    error = assert_raises(ArgumentError) { build(units: rejected) }
    refute_includes error.message, rejected
    assert_raises(ArgumentError) { build(units: 1.5) }
  end

  def test_line_number_must_be_a_positive_integer
    assert_raises(ArgumentError) { build(line_number: 0) }
    assert_raises(ArgumentError) { build(line_number: -1) }
    assert_raises(ArgumentError) { build(line_number: "1") }
  end

  def test_billed_amount_zero_allowed_negative_rejected_without_echoing
    zero = Money.new(0, "USD")
    assert build(billed_amount: zero)
    negative = Money.new(-1, "USD")
    error = assert_raises(ArgumentError) { build(billed_amount: negative) }
    refute_includes error.message, "-1"
  end
end
