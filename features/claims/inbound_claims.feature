@claims @inbound
Feature: Inbound normalized claims
  Identifying fields are vault tokens; diagnosis codes never appear raw; procedure codes are stored as codes.

  Scenario: An unsupported operation fails closed
    Given the claims intake adapter does not implement send_remittance
    When send_remittance is invoked on the claims intake adapter
    Then UnsupportedOperation is raised for operation "send_remittance"
