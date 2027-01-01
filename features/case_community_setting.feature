Feature: A Case may sit in a community setting
  As a community health representative
  I want a Case to be recorded in a community rather than a facility
  So that home visits and outreach are tracked where they happen,
  without leaking community Cases into facility or other-tenant listings

  Background:
    Given a tenant "tnt_cs" with facility "fac_north"

  Scenario: Create a community-setting Case
    When I create a community-setting case for patient "pt_cs_001" in community "cmty_alpha"
    Then the community-setting case is saved in tenant "tnt_cs"
    And the community-setting case has no facility
    And the community-setting case's care setting is determined as "community"

  Scenario: A facility-filtered listing does not show a community-setting Case
    Given a facility-setting case for patient "pt_cs_101" at facility "fac_north"
    When I create a community-setting case for patient "pt_cs_001" in community "cmty_alpha"
    Then the facility "fac_north" case listing shows only patient "pt_cs_101"
    And a case listing with no facility shows no cases

  Scenario: A community-filtered listing in another tenant does not show it
    When I create a community-setting case for patient "pt_cs_001" in community "cmty_alpha"
    And I switch to tenant "tnt_cs_other" for community-setting cases
    Then the community "cmty_alpha" case listing shows no cases

  Scenario: A community setting without a community identifier is rejected
    When I try to create a community-setting case for patient "pt_cs_002" with no community
    Then the community-setting case is rejected on "community_identifier"
