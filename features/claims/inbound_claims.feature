@claims @inbound
Feature: Inbound normalized claims
  Vendor-neutral inbound claim values must carry vault tokens only, never raw demographics or codes.

  Background:
    Given a tenant "tnt_inbound_claim" with facility "fac_inbound_claim"
    And the fixture claims adapter holds one synthetic professional claim with one CPT 99213 line

  Scenario: The fixture adapter answers normalized claims
    When inbound claims are fetched
    Then one InboundClaim is answered with one line for CPT 99213

  Scenario: Identifying fields are tokens only
    When inbound claims are fetched
    Then the claim patient claim control rendering and diagnosis fields are vault tokens only
    And no field holds a name date of birth member number or diagnosis code

  Scenario: An unmatched patient is reported, never guessed
    Given the fixture claim patient is not registered in the vault
    When inbound claims are fetched
    Then the claim patient is "unmatched"

  Scenario: An unsupported operation fails closed
    Given the claims intake adapter does not implement send_remittance
    When send_remittance is invoked on the claims intake adapter
    Then UnsupportedOperation is raised for operation "send_remittance"