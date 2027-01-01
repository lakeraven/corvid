# frozen_string_literal: true

# Shared documentation for adapters that do not implement payer claims intake.
CLAIMS_INTAKE_CONTRACT_UNSUPPORTED = {
  fetch_inbound_claims: "Adapter has no payer claims intake backend; fetch_inbound_claims is not wired",
  send_acknowledgment: "Adapter has no payer claims intake backend; send_acknowledgment is not wired",
  send_remittance: "Adapter has no payer claims intake backend; send_remittance is not wired"
}.freeze
