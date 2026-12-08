Feature: Generated data dictionary

  Scenario: The committed dictionary matches today's schema
    When the dictionary task runs against the test schema
    Then its output equals docs/data-dictionary.md

  Scenario: An undocumented column fails
    Given a corvid table with a column that has no description
    When the dictionary check runs
    Then it fails naming the table and column

  Scenario: A stale dictionary fails
    Given docs/data-dictionary.md was generated before a migration added a column
    When the dictionary check runs
    Then it fails saying the dictionary must be regenerated

  Scenario: Token columns are always marked token
    Then every column whose name ends in _token is marked token
    And no column marked value has a name ADR 0003 forbids for free text
