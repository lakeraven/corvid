Feature: US Core tribal affiliation mapping
  Check synthetic tribe and community codes against code-set versions and surface
  deprecated, unknown or unverifiable codes for reconciliation without silent drops.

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
