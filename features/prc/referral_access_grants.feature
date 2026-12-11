@referral_access_grants
Feature: Referral access grants
  Cross-facility referral visibility for external providers is gated by
  time-limited grants scoped to a single referral. Without a valid grant the
  gate fails closed and exposes no clinical detail.

  Scenario: An unexpired grant permits referral status only
    Given a referral with an unexpired access grant for external provider "ext_prov_86"
    When access is checked for that grantee before the grant expires
    Then access is permitted with status fields only

  Scenario: No grant denies access
    Given a referral with no access grants
    When access is checked for external provider "ext_prov_86"
    Then access is denied with reason "no grant"

  Scenario: An expired grant denies access
    Given a referral with an access grant that expired yesterday
    When access is checked for that grantee at the current time
    Then access is denied with reason "expired"

  Scenario: A revoked grant denies access
    Given a referral with a revoked access grant for external provider "ext_prov_86"
    When access is checked for that grantee before the grant would expire
    Then access is denied with reason "revoked"

  Scenario: A grant on another referral does not authorize this one
    Given a referral with no access grants
    And another referral has an access grant for external provider "ext_prov_86"
    When access is checked for that grantee on the first referral
    Then access is denied with reason "no grant"

  Scenario: A missing grantee identifier cannot determine access
    Given a referral with an unexpired access grant for external provider "ext_prov_86"
    When access is checked with no grantee identifier
    Then access is denied with reason "could not determine"
