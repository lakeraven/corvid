Feature: ValueSet/$expand
  Scenario: Expand a SNOMED implicit value set
    Given a ValueSet for all descendants of SNOMED 73211009 (Diabetes mellitus)
    When I POST ValueSet/$expand
    Then the expansion contains SNOMED 44054006 (Type 2 diabetes)
    And each concept carries system, code, and display
    And the expansion records the SNOMED CodeSystem version used

  Scenario: Expand a LOINC value set
    Given a ValueSet that includes LOINC 4548-4
    When I POST ValueSet/$expand
    Then the expansion contains LOINC 4548-4
    And the expansion records the LOINC CodeSystem version used

  Scenario: Expand a local IHS value set with paging
    Given a local IHS ValueSet of 500 concepts
    When I $expand with count=100 and offset=100
    Then exactly 100 concepts are returned and total is 500

  Scenario: activeOnly excludes retired concepts
    Given a CodeSystem with an inactive concept
    When I $expand with activeOnly=true
    Then the inactive concept is absent

  Scenario: An unknown code system is an error, not an empty expansion
    Given a ValueSet that includes a code system that is not loaded
    When I POST ValueSet/$expand
    Then the response is an OperationOutcome naming the unknown code system
    And no expansion is returned

  Scenario: includeDesignations returns concept designations when present
    Given a ValueSet that includes SNOMED 44054006 with designations requested
    When I POST ValueSet/$expand
    Then the expansion concept includes a designation for Type II diabetes mellitus

  Scenario: Text filter narrows expansion by display substring
    Given a ValueSet that includes all LOINC fixture codes
    When I $expand with filter=Glucose
    Then the expansion contains only LOINC 2345-7