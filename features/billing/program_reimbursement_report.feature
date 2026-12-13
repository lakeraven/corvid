Feature: Program reimbursement report
  As a billing coordinator
  I want a read-only report over paid claim submissions for a date range
  So that billed and paid totals and the program shares are restated from
  stored amounts and a configured share rule, never recomputed or defaulted

  Background:
    Given a program share rule "state 50%, local 50%" effective for the period
    And these paid claim submissions for tenant "tnt_example"
      | provider   | quarter | billed | paid  |
      | Provider A | Q1      | 100.00 | 80.00 |
      | Provider B | Q1      | 50.00  | 50.00 |
      | Provider A | Q2      | 30.00  | 25.00 |
    And a paid claim submission for another tenant "tnt_other_example" in the same period

  Scenario: Summary for a date range
    When a billing coordinator runs the report for Q1 and Q2
    Then billed is 180.00 and paid is 155.00
    And the state share is 77.50 and the local share is 77.50

  Scenario: Grouped by provider and by quarter
    When the report is grouped by provider
    Then Provider A shows billed 130.00 and paid 105.00
    When the report is grouped by quarter
    Then Q1 shows paid 130.00

  Scenario: Amounts are restated, never recalculated
    Then every total equals the sum of the stored claim amounts

  Scenario: No share rule means no shares
    Given no share rule is configured for the period
    When the report runs
    Then totals are shown
    And shares are reported as "could not determine", not 0 and not a default split

  Scenario: CSV export
    When the report is exported as CSV
    Then the CSV has the reimbursement headers and the same totals
