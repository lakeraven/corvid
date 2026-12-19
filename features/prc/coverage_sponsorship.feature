Feature: Coverage records tribal sponsorship of premiums (corvid#925)
  As a PRC benefits coordinator
  I want a coverage to record who sponsors its premium and through when it is paid
  So that a tribally sponsored premium is visible without guessing when data is missing

  Background:
    Given the coverage sponsorship tenant is "tnt_925"

  Scenario: A tribal sponsorship records its premium in cents
    When I record a "tribal" sponsorship by "org_925_sponsor_a" for coverage "cov_925_a" of patient "pt_925_a" with premium 17490 cents paid through "2026-06-30"
    Then the sponsorship for coverage "cov_925_a" has premium 17490 cents
    And the sponsorship for coverage "cov_925_a" has a premium of 174.90 "USD"

  Scenario: An unknown premium amount stays unknown
    When I record a "tribal" sponsorship by "org_925_sponsor_a" for coverage "cov_925_b" of patient "pt_925_b" with an unknown premium paid through "2026-06-30"
    Then the sponsorship for coverage "cov_925_b" has an unknown premium amount

  Scenario Outline: Premium status as of a day
    When I record a "tribal" sponsorship by "org_925_sponsor_a" for coverage "<coverage>" of patient "pt_925_c" with premium 17490 cents paid through "<paid_through>"
    Then the premium status for coverage "<coverage>" as of "<as_of>" is "<status>"

    Examples:
      | coverage    | paid_through | as_of      | status              |
      | cov_925_c1  | 2026-06-30   | 2026-06-30 | paid_through        |
      | cov_925_c2  | 2026-06-30   | 2026-07-01 | lapsed              |
      | cov_925_c3  |              | 2026-06-15 | could_not_determine |
