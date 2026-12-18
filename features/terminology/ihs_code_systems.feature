Feature: IHS code systems published as FHIR CodeSystems
  IHS eligibility and beneficiary type codes are published as FHIR R4
  CodeSystem resources. Publishing a vocabulary decides nothing about
  eligibility: a code that is missing or not in the table could not be
  determined, and is never a "no".

  Scenario: Look up a known eligibility code
    When I look up IHS eligibility code "C"
    Then the IHS code is found with display "CHS & Direct"

  Scenario: Look up a known beneficiary code
    When I look up IHS beneficiary code "01"
    Then the IHS code is found with display "Indian or Alaskan Native"

  Scenario: An unknown code cannot be determined
    When I look up IHS eligibility code "Z"
    Then the IHS code is not found
    And the IHS lookup could not determine the code because it is "unknown_code"
    And the IHS lookup has no display

  Scenario: A missing code cannot be determined
    When I look up IHS eligibility code with no code
    Then the IHS code is not found
    And the IHS lookup could not determine the code because it is "missing_code"
    And the IHS lookup has no display

  Scenario: Expand the whole beneficiary system
    Given a terminology registry with the IHS code systems registered
    When I expand a ValueSet that includes the whole IHS beneficiary system
    Then the IHS expansion total is 31
    And the IHS expansion contains beneficiary code "01" with display "Indian or Alaskan Native"

  Scenario: Concept status is not asserted
    Given a terminology registry with the IHS code systems registered
    When I expand the whole IHS eligibility system with activeOnly
    Then the IHS expansion fails because concept status is unknown
