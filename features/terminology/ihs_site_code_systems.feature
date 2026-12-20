Feature: IHS site code systems published as FHIR CodeSystems
  IHS service unit, community and health record category codes are assigned
  by IHS and by each site. Corvid publishes each as a definition-only FHIR R4
  CodeSystem with no codes, and a site supplies its own table. A code that is
  missing, not in the site table, or looked up with no table could not be
  determined, and is never a "no".

  Scenario: The shipped service unit system has no codes
    When I look up shipped IHS service unit code "EX01"
    Then the IHS site code is not found
    And the IHS site lookup could not determine the code because it is "concepts_not_present"
    And the IHS site lookup has no display

  Scenario: The shipped community system cannot be expanded
    Given a terminology registry with the shipped IHS site code systems registered
    When I expand a ValueSet that includes the whole shipped IHS community system
    Then the IHS site expansion fails because the code system is incomplete

  Scenario: A synthetic site table finds a code
    Given the synthetic IHS site table "service-unit-complete.json" is loaded
    When I look up IHS site table code "EX01"
    Then the IHS site code is found with display "Example Service Unit One"

  Scenario: An unknown code in the site table cannot be determined
    Given the synthetic IHS site table "community-complete.json" is loaded
    When I look up IHS site table code "EX99"
    Then the IHS site code is not found
    And the IHS site lookup could not determine the code because it is "unknown_code"
    And the IHS site lookup has no display

  Scenario: A missing code in the site table cannot be determined
    Given the synthetic IHS site table "health-record-category-complete.json" is loaded
    When I look up IHS site table code with no code
    Then the IHS site code is not found
    And the IHS site lookup could not determine the code because it is "missing_code"

  Scenario: A code outside a fragment site table cannot be determined
    Given the synthetic IHS site table "service-unit-fragment.json" is loaded
    When I look up IHS site table code "EX02"
    Then the IHS site code is not found
    And the IHS site lookup could not determine the code because it is "unknown_code"

  Scenario Outline: A malformed site table is refused
    When I load the synthetic IHS site table "service-unit-complete.json" with <defect>
    Then the IHS site table is refused

    Examples:
      | defect                 |
      | no concepts            |
      | a duplicate code       |
      | a blank display        |
      | an unknown url         |
      | content not-present    |
      | a nested concept       |
      | no version             |
