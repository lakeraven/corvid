@referral_follow_up_requests
Feature: Referral follow-up requests
  When a treating provider finds a PRC patient needs more care than the
  current authorization covers, staff enter the provider's follow-up request
  against the existing referral: recommended services, diagnosis codes and
  urgency. The code lists are kept only as vault tokens, so no Corvid row
  holds a diagnosis. Identifiers are bounded tokens, never free text. A
  provider may only
  request follow-up on referrals whose care team they are on. Missing or
  unknown data fails closed and says whether the result could not be
  determined or was determined no. Submitting never changes the referral.

  Background:
    Given an authorized referral in tenant "tnt_960" whose care team includes provider "pr_960_treating"

  Scenario: Staff enter a follow-up request for a treating provider on the care team
    When staff "staff_960" enter a follow-up request for provider "pr_960_treating" with diagnosis "C50.911" and service "99214"
    Then the follow-up request is submitted
    And the follow-up request is saved against the referral
    And the referral status is unchanged by the follow-up request

  Scenario: A malformed ICD-10-CM code is refused
    When staff "staff_960" enter a follow-up request for provider "pr_960_treating" with diagnosis "c50.911" and service "99214"
    Then the follow-up request is determined no because "invalid_diagnosis_code"
    And no follow-up request is saved

  Scenario: A provider not on the referral's care team is refused
    When staff "staff_960" enter a follow-up request for provider "pr_960_other" with diagnosis "C50.911" and service "99214"
    Then the follow-up request is determined no because "provider_not_on_referral"
    And no follow-up request is saved

  Scenario: A referral in another tenant cannot be determined
    When staff in tenant "tnt_960_other" enter a follow-up request for provider "pr_960_treating" on the same referral identifier
    Then the follow-up request could not be determined because "referral_not_found"
    And no follow-up request is saved

  Scenario: A case with no care team cannot be determined
    Given the referral's case has no care team
    When staff "staff_960" enter a follow-up request for provider "pr_960_treating" with diagnosis "C50.911" and service "99214"
    Then the follow-up request could not be determined because "care_team_unknown"
    And no follow-up request is saved

  Scenario: A request stores its codes only as vault tokens
    When staff "staff_960" enter a follow-up request for provider "pr_960_treating" with diagnoses "C50.911,R92.8" and services "99214,J9355"
    Then the follow-up request is submitted
    And no column of the saved follow-up request holds "C50.911", "R92.8", "99214" or "J9355"
    And the saved diagnosis codes read back from the vault as "C50.911,R92.8"
    And the saved service codes read back from the vault as "99214,J9355"

  Scenario: Free text as the entering staff identifier is refused
    When staff "Front desk staff member" enter a follow-up request for provider "pr_960_treating" with diagnosis "C50.911" and service "99214"
    Then the follow-up request is determined no because "invalid_entered_by"
    And no follow-up request is saved

  Scenario: A provider whose care-team membership has not started is refused
    Given provider "pr_960_future" joins the referral's care team only from tomorrow
    When staff "staff_960" enter a follow-up request for provider "pr_960_future" with diagnosis "C50.911" and service "99214"
    Then the follow-up request is determined no because "provider_not_on_referral"
    And no follow-up request is saved

  Scenario: Input checks come before the referral lookup
    When staff in tenant "tnt_960_other" enter a follow-up request for provider "pr_960_treating" with diagnosis "c50.911" on the same referral identifier
    Then the follow-up request is determined no because "invalid_diagnosis_code"
    And no follow-up request is saved
