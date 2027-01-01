# frozen_string_literal: true

require "minitest/autorun"
require "date"
require "money"
require "corvid/claims/inbound_claim"
require "corvid/claims/inbound_claim_line"
require "corvid/claims/other_payer_payment"

class Corvid::Claims::InboundClaimTest < Minitest::Test
  SERVICE_FROM = Date.new(2001, 3, 17)
  LINE = Corvid::Claims::InboundClaimLine.new(
    line_number: 1,
    procedure_code: "99213",
    units: 1,
    service_date_from: SERVICE_FROM,
    service_date_to: SERVICE_FROM,
    billed_amount: Money.new(12_500, "USD")
  )

  PT_TOKEN = "pt_01SYNTHET1C000000000000001"
  SF_TOKEN = "sf_01SYNTHET1C000000000000001"
  CC_TOKEN = "cc_01SYNTHET1C000000000000001"
  PY_TOKEN = "py_01SYNTHET1C000000000000001"
  PY_TOKEN_2 = "py_01SYNTHET1C000000000000002"

  def build(**overrides)
    defaults = {
      tenant_identifier: "tnt_claim_test",
      source_file_token: SF_TOKEN,
      claim_control_token: CC_TOKEN,
      patient_token: :unmatched,
      billing_provider_npi: "1234567890",
      claim_type: :professional,
      lines: [ LINE ]
    }
    Corvid::Claims::InboundClaim.new(**defaults.merge(overrides))
  end

  def test_claim_type_must_be_professional_or_institutional
    assert_raises(ArgumentError) { build(claim_type: :dental) }
  end

  def test_patient_token_is_unmatched_symbol_or_vault_token
    assert_raises(ArgumentError) { build(patient_token: nil) }
    assert_raises(ArgumentError) { build(patient_token: "unmatched") }
    assert build(patient_token: :unmatched)
    assert build(patient_token: PT_TOKEN)
  end

  def test_invalid_token_shape_raises_without_echoing_value
    rejected = "BADTOKEN"
    error = assert_raises(ArgumentError) { build(claim_control_token: rejected) }
    refute_includes error.message, rejected
  end

  def test_tenant_identifier_blank_raises
    assert_raises(ArgumentError) { build(tenant_identifier: "") }
    assert_raises(ArgumentError) { build(tenant_identifier: "   ") }
  end

  def test_billing_provider_npi_nil_allowed_invalid_shape_raises_without_echoing
    assert build(billing_provider_npi: nil)
    rejected = "12345"
    error = assert_raises(ArgumentError) { build(billing_provider_npi: rejected) }
    refute_includes error.message, rejected
  end

  def test_diagnosis_token_must_be_vault_token_without_echoing_rejected_value
    rejected = "NOT_A_VAULT_TOKEN"
    error = assert_raises(ArgumentError) { build(diagnosis_token: rejected) }
    refute_includes error.message, rejected
  end

  def test_subscriber_token_must_be_vault_token_without_echoing_rejected_value
    rejected = "NOT_A_VAULT_TOKEN"
    error = assert_raises(ArgumentError) { build(subscriber_token: rejected) }
    refute_includes error.message, rejected
  end

  def test_other_payer_payer_token_must_be_vault_token_without_echoing_rejected_value
    rejected = "NOT_A_VAULT_TOKEN"
    error = assert_raises(ArgumentError) do
      payment = Corvid::Claims::OtherPayerPayment.new(payer_token: rejected, paid_amount: nil)
      build(other_payer_payments: [ payment ])
    end
    refute_includes error.message, rejected
  end

  def test_legacy_or_raw_identifiers_rejected_as_vault_tokens_without_echoing
    %w[jane_doe ssn_123-45-6789 dx_E119].each do |rejected|
      error = assert_raises(ArgumentError) { build(diagnosis_token: rejected) }
      refute_includes error.message, rejected
    end
  end

  def test_patient_token_rejects_well_formed_non_pt_vault_token_without_echoing
    rejected = SF_TOKEN
    error = assert_raises(ArgumentError) { build(patient_token: rejected) }
    refute_includes error.message, rejected
  end

  def test_rejects_two_lines_with_the_same_line_number
    duplicate = Corvid::Claims::InboundClaimLine.new(
      line_number: 1,
      procedure_code: "99214",
      units: 1,
      service_date_from: SERVICE_FROM,
      service_date_to: SERVICE_FROM,
      billed_amount: Money.new(10_000, "USD")
    )
    assert_raises(ArgumentError) { build(lines: [ LINE, duplicate ]) }
  end

  def test_empty_lines_raises
    assert_raises(ArgumentError) { build(lines: []) }
  end

  def test_lines_and_other_payer_payments_are_frozen
    claim = build(
      other_payer_payments: [
        Corvid::Claims::OtherPayerPayment.new(payer_token: PY_TOKEN, paid_amount: nil)
      ]
    )
    assert_predicate claim.lines, :frozen?
    assert_predicate claim.other_payer_payments, :frozen?
  end

  def test_other_payer_paid_amount_nil_means_not_reported
    payment = Corvid::Claims::OtherPayerPayment.new(
      payer_token: PY_TOKEN,
      paid_amount: nil
    )
    assert_nil payment.paid_amount
  end

  def test_bill_type_and_drg_default_nil
    claim = build
    assert_nil claim.bill_type
    assert_nil claim.drg
  end

  def test_bill_type_shape_enforced_without_echoing_rejected_value
    rejected = "ABCD"
    error = assert_raises(ArgumentError) { build(bill_type: rejected) }
    refute_includes error.message, rejected
  end

  def test_drg_shape_enforced_without_echoing_rejected_value
    rejected = "ABCD"
    error = assert_raises(ArgumentError) { build(drg: rejected) }
    refute_includes error.message, rejected
  end

  def test_bill_type_and_drg_accept_valid_shapes
    assert build(bill_type: "0131")
    assert build(bill_type: "131")
    assert build(drg: "470")
  end

  def test_tenant_identifier_and_tokens_are_frozen_and_isolated_from_caller_mutation
    tenant_identifier = +"tnt_claim_test"
    source_file_token = +SF_TOKEN
    claim_control_token = +CC_TOKEN

    claim = build(
      tenant_identifier: tenant_identifier,
      source_file_token: source_file_token,
      claim_control_token: claim_control_token
    )

    assert_predicate claim.tenant_identifier, :frozen?
    assert_predicate claim.source_file_token, :frozen?
    assert_predicate claim.claim_control_token, :frozen?

    tenant_identifier << "x"
    source_file_token.replace("mutated")
    claim_control_token << "y"

    assert_equal "tnt_claim_test", claim.tenant_identifier
    assert_equal SF_TOKEN, claim.source_file_token
    assert_equal CC_TOKEN, claim.claim_control_token
  end

  def test_raises_when_line_billed_amounts_and_other_payer_paid_amounts_use_multiple_currencies
    eur_payment = Corvid::Claims::OtherPayerPayment.new(
      payer_token: PY_TOKEN_2,
      paid_amount: Money.new(500, "EUR")
    )
    assert_raises(ArgumentError) { build(other_payer_payments: [ eur_payment ]) }

    eur_line = Corvid::Claims::InboundClaimLine.new(
      line_number: 2,
      procedure_code: "99214",
      units: 1,
      service_date_from: SERVICE_FROM,
      service_date_to: SERVICE_FROM,
      billed_amount: Money.new(10_000, "EUR")
    )
    assert_raises(ArgumentError) { build(lines: [ LINE, eur_line ]) }
  end

  def test_rejects_line_that_is_subclass_of_inbound_claim_line
    subclass_line = Class.new(Corvid::Claims::InboundClaimLine).new(
      line_number: 1,
      procedure_code: "99213",
      units: 1,
      service_date_from: SERVICE_FROM,
      service_date_to: SERVICE_FROM,
      billed_amount: Money.new(12_500, "USD")
    )
    assert_raises(ArgumentError) { build(lines: [ subclass_line ]) }
  end

  def test_patient_matched_is_false_for_unmatched_and_true_for_vault_token
    refute_predicate build(patient_token: :unmatched), :patient_matched?
    assert_predicate build(patient_token: PT_TOKEN), :patient_matched?
  end
end
