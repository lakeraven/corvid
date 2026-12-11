Feature: Eligibility EDI dashboard data service
  As a host application developer
  I need EligibilityDashboardService to expose adapter wiring and demo check data
  So that I can render an eligibility dashboard without engine views

  Background:
    Given a tenant "tenant-a" with facility "fac_elig_dash"
    And the eligibility EDI dashboard edi adapter is reset

  Scenario: Adapter not wired reports not configured status
    When I query eligibility EDI dashboard adapter status for tenant "tenant-a"
    Then the eligibility EDI dashboard adapter status should be "not_configured"
    And the eligibility EDI dashboard adapter status should not be "ok"

  Scenario: Mock EDI adapter wired reports unknown status never ok
    Given the eligibility EDI dashboard uses a fresh MockAdapter as edi adapter
    When I query eligibility EDI dashboard adapter status for tenant "tenant-a"
    Then the eligibility EDI dashboard adapter status should be "unknown"
    And the eligibility EDI dashboard adapter status should not be "ok"
    And the eligibility EDI dashboard adapter class should be "Corvid::Adapters::MockAdapter"

  Scenario: Demo check against MockAdapter without coverage is not confirmed
    Given the eligibility EDI dashboard uses a fresh MockAdapter as edi adapter
    When I run the eligibility EDI dashboard demo check for tenant "tenant-a"
    Then the eligibility EDI dashboard demo outcome should be "not_confirmed"
    And the eligibility EDI dashboard demo eligible flag should be unset

  Scenario: Demo check against MockAdapter with seeded coverage is eligible
    Given the eligibility EDI dashboard uses a fresh MockAdapter as edi adapter
    And MockAdapter coverage for demo patient "pt-seed-001" and payer "MOCK_PAYER" is eligible
    When I run the eligibility EDI dashboard demo check for tenant "tenant-a"
    Then the eligibility EDI dashboard demo outcome should be "eligible"
    And the eligibility EDI dashboard demo eligible flag should be true

  Scenario: Demo check rescues adapter errors with sanitized message
    Given the eligibility EDI dashboard edi adapter raises a synthetic timeout
    When I run the eligibility EDI dashboard demo check for tenant "tenant-a"
    Then the eligibility EDI dashboard demo outcome should be "error"
    And the eligibility EDI dashboard demo error message should be "[REDACTED]"
    And the eligibility EDI dashboard demo result should not expose raw PHI from the error

  Scenario: Demo check refuses non-seed patient identifiers
    When I run the eligibility EDI dashboard demo check for tenant "tenant-a" with patient "pt-real-999"
    Then the eligibility EDI dashboard demo check should be refused as non-synthetic

  Scenario: Recent eligibility checks are unavailable until audit log exists
    When I query eligibility EDI dashboard recent checks for tenant "tenant-a" with limit 20
    Then the eligibility EDI dashboard recent checks should be unavailable
    And the eligibility EDI dashboard recent checks reason should be "audit log not available"
    And the eligibility EDI dashboard recent checks list should be empty
