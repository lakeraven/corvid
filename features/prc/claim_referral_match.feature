# frozen_string_literal: true

Feature: Claim submission requires a matching PRC referral at the billing facility
  A claim that names a referral identifier must resolve to that referral at this
  facility or submission is refused. Absence of a match is not permission.

  Background:
    Given a tenant "tnt_example" with facilities "fac_a" and "fac_b"
    And the submission clock is frozen at "2001-03-17"
    And an authorized PRC referral "rf_001" for patient "pt_001" at facility "fac_b"
    And the billing adapter is configured

  Scenario: Cross-facility referral identifier is refused
    Given a draft claim at facility "fac_a" for patient "pt_001" naming referral "rf_001"
    When claim submission is attempted
    Then claim submission should be refused with "referral rf_001 not found at this facility"
    And the claim should remain a draft
    And the billing adapter should not have received submit_claim

  Scenario: Unknown referral identifier is refused
    Given a draft claim at facility "fac_a" for patient "pt_001" naming referral "rf_missing"
    When claim submission is attempted
    Then claim submission should be refused with "referral rf_missing not found at this facility"
    And the claim should remain a draft
    And the billing adapter should not have received submit_claim

  Scenario: Claim with no referral identifier submits through existing gates
    Given a draft claim at facility "fac_a" for patient "pt_001" with no referral identifier
    When claim submission is attempted
    Then the claim should be submitted successfully
    And a claim submission record should be created with status "submitted"

  Scenario: Matching authorized referral at this facility submits
    Given an authorized PRC referral "rf_002" for patient "pt_001" at facility "fac_a"
    And a draft claim at facility "fac_a" for patient "pt_001" naming referral "rf_002"
    When claim submission is attempted
    Then the claim should be submitted successfully
    And a claim submission record should be created with status "submitted"