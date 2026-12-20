Feature: PRC code systems published as FHIR CodeSystems
  CHS authorization (approval) status codes and PRC medical priority levels
  are published as FHIR R4 CodeSystem resources. Publishing a vocabulary
  decides nothing about authorization or priority: a code that is missing or
  not in the table could not be determined, and is never a "no".

  Scenario: Look up a known authorization status code
    When I look up PRC authorization status code "A"
    Then the PRC code is found with display "APPROVED"

  Scenario: Look up a known medical priority code
    When I look up PRC medical priority code "1"
    Then the PRC code is found with display "CORE (Priority 1): Essential"

  Scenario: An unknown code cannot be determined
    When I look up PRC medical priority code "5"
    Then the PRC code is not found
    And the PRC lookup could not determine the code because it is "unknown_code"
    And the PRC lookup has no display

  Scenario: A missing code cannot be determined
    When I look up PRC authorization status code with no code
    Then the PRC code is not found
    And the PRC lookup could not determine the code because it is "missing_code"
    And the PRC lookup has no display

  Scenario: Expand the whole medical priority system
    Given a terminology registry with the PRC code systems registered
    When I expand a ValueSet that includes the whole PRC medical priority system
    Then the PRC expansion total is 4
    And the PRC expansion contains medical priority code "1" with display "CORE (Priority 1): Essential"

  Scenario: Concept status is not asserted
    Given a terminology registry with the PRC code systems registered
    When I expand the whole PRC authorization status system with activeOnly
    Then the PRC expansion fails because concept status is unknown
