Feature: US Core tribal affiliation mapping
  Map internal synthetic tribe and community codes to US Core Patient extensions and back,
  and surface deprecated or unknown codes for reconciliation without silent drops.

  Scenario: Round-trip a tribal-affiliation Patient
    Given a US Core tribal affiliation internal record with tribe "SYN-T01", community "SYN-C01", and isEnrolled true
    When Corvid exports that record onto a synthetic FHIR Patient and re-imports US Core tribal affiliation
    Then US Core tribal affiliation tribalAffiliation and isEnrolled survive the round-trip with no loss

  Scenario: Deprecated community code flagged, not dropped
    Given a US Core tribal affiliation internal record with tribe "SYN-T01" and deprecated community code "SYN-C99"
    And US Core tribal affiliation code sets mark "SYN-C99" deprecated
    When Corvid reconciles US Core tribal affiliation against those code sets
    Then the US Core tribal affiliation community code is flagged for reconciliation
    And the US Core tribal affiliation community code remains on the internal record

  Scenario: Unknown tribe code flagged for reconciliation
    Given a US Core tribal affiliation internal record with unknown tribe code "SYN-T99" and community "SYN-C01"
    And US Core tribal affiliation code sets recognize "SYN-C01" as active only
    When Corvid reconciles US Core tribal affiliation against those code sets
    Then the US Core tribal affiliation tribe code is flagged for reconciliation with status unknown

  Scenario: Missing code set reports unverifiable, not clean
    Given a US Core tribal affiliation internal record with tribe "SYN-T01" and community "SYN-C01"
    When Corvid reconciles US Core tribal affiliation with no code sets supplied
    Then US Core tribal affiliation reconciliation is not clean
    And US Core tribal affiliation reconciliation flags are unverifiable

  Scenario: isEnrolled absent stays unknown after a round trip
    Given a US Core tribal affiliation internal record with tribe "SYN-T01" and isEnrolled not recorded
    When Corvid exports that record onto a synthetic FHIR Patient and re-imports US Core tribal affiliation
    Then US Core tribal affiliation isEnrolled remains not recorded after the round trip