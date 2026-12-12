Feature: ConceptMap translation for synthetic terminology
  As a terminology consumer
  I need ConceptMap/$translate semantics for local and standard code systems
  So that unmapped codes are explicit and equivalence is preserved on round trip

  Background:
    Given a tenant "tnt_434_feat" for concept map translation
    And an active synthetic concept map from local to standard codes

  Scenario: Translate a local code to a standard code
    When I translate concept map code "LOC-001" in the local synthetic system forward
    Then the concept map translation result should be true
    And the concept map translation outcome should be mapped
    And the concept map translation match should have equivalence "equivalent"
    And the concept map translation match code should be "STD-100"

  Scenario: Round trip preserves equivalence
    When I translate concept map code "LOC-001" in the local synthetic system forward
    Then the concept map translation match code should be "STD-100"
    And the concept map translation match should have equivalence "equivalent"
    And I translate the last concept map match code in the standard synthetic system in reverse
    Then the concept map translation match code should be "LOC-001"
    And the concept map translation match should have equivalence "equivalent"

  Scenario: Unmapped code returns an explicit no-match
    When I translate concept map code "LOC-MISSING" in the local synthetic system forward
    Then the concept map translation result should be false
    And the concept map translation outcome should be no_mapping
    And the concept map translation should have no matches

  Scenario: Unknown system returns could not determine
    When I translate concept map code "LOC-001" in system "http://example.org/fhir/CodeSystem/unknown-local" forward
    Then the concept map translation result should be false
    And the concept map translation outcome should be unknown_system
