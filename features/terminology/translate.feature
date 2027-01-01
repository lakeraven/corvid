@terminology_translate
Feature: Terminology ConceptMap/$translate
  Corvid asks a configured FHIR terminology server to translate codes and never guesses a mapping.

  Background:
    Given a stub FHIR terminology translate server

  Scenario: Mapped code returns its target and the server's equivalence
  Given the terminology translate server maps IHS SYN-001 to SNOMED 0000001 as equivalent
  When I translate code "SYN-001" from the synthetic IHS system toward SNOMED CT
  Then the translation is matched
  And the translation target is "0000001"
  And the translation equivalence is "equivalent"

  Scenario: Reverse translation maps SNOMED CT toward the IHS system
  Given the terminology translate server maps SNOMED 0000001 to IHS SYN-001 as relatedto when reversed
  When I reverse-translate code "0000001" from SNOMED CT toward the synthetic IHS system
  Then the translation is matched
  And the translation target is "SYN-001"
  And the translation equivalence is "relatedto"

  Scenario: Unmapped code is an explicit no-match without a target
  Given the terminology translate server reports no mapping for IHS SYN-999
  When I translate code "SYN-999" from the synthetic IHS system toward SNOMED CT
  Then the translation is a no-match
  And there is no translation target

  @terminology_translate_fail_closed
  Scenario Outline: Fail closed when the server cannot answer reliably
  Given terminology translate is <condition>
  When I translate code "SYN-001" from the synthetic IHS system toward SNOMED CT
  Then the translation could not be determined
  And there is no translation target
  And the translation reason is <reason>

  Examples:
    | condition              | reason             |
    | not configured         | not_configured     |
    | timing out             | timeout            |
    | returning HTTP 500     | http_error         |
    | missing result boolean | malformed_response |