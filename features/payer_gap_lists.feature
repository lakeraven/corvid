Feature: Payer gap lists
  Scenario: A gap from a current list is open
    Given a list for payer "PAYER-A" covering 2027 with an open gap for "pat-tok-1"
    Then gaps for "pat-tok-1" on 2027-03-01 include it as open
  Scenario: A gap from an expired list is stale
    Given the 2026 list's gap for "pat-tok-1"
    Then on 2027-03-01 it shows as stale, not open
  Scenario: Fail closed without a tenant
    Given no tenant is set
    When a list is recorded
    Then it raises before any write
