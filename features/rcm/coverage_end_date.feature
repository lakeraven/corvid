# frozen_string_literal: true

@rcm_coverage_end_date
Feature: A missing coverage end date is never open-ended
  A nil coverage end on a plan must not mean open-ended coverage. Only the payer's
  year-9999 placeholder is open-ended; absence or garbage is refused.

  Scenario: the payer's open-ended placeholder parses as open-ended
    When the coverage end "99991231" is parsed
    Then the result is the open-ended marker

  Scenario: a real date parses as that date
    When the coverage end "20271231" is parsed
    Then the result is 31 December 2027

  Scenario: a dashed real date parses as that date
    When the coverage end "2001-03-17" is parsed
    Then the result is 17 March 2001

  Scenario Outline: a missing or unreadable end date is refused (fail closed)
    When the coverage end <value> is parsed
    Then parsing reports the date could not be determined
    And the result is not the open-ended marker

    Examples:
      | value        |
      | nil          |
      | ""           |
      | "   "        |
      | "2027-13-01" |