@claims @inbound
Feature: Inbound normalized claims
  Vendor-neutral inbound claim values must carry vault tokens only, never raw demographics or codes.

  Scenario: An unsupported operation fails closed
    Given the claims intake adapter does not implement send_remittance
    When send_remittance is invoked on the claims intake adapter
    Then UnsupportedOperation is raised for operation "send_remittance"