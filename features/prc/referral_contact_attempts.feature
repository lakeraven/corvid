@referral_contact_attempts
Feature: Referral contact attempts
  A referral records each contact attempt with its channel and outcome, so
  programs can judge follow-up by how many times staff tried to reach a
  client and what happened. Attempts are codes only and append-only, and
  recording one never moves the referral's status or fulfilment.

  Scenario: Three failed attempts are kept in order
    Given a referral with no contact attempts
    When staff record three "not reached" phone attempts
    Then the referral shows 3 contact attempts, latest outcome "not reached"
    And the contact attempts are listed oldest first
    And the referral status is unchanged by the contact attempts

  Scenario: An attempt without a confirming staff identifier is refused
    Given a referral with no contact attempts
    When a contact attempt is recorded with no staff identifier
    Then no contact attempt is saved

  Scenario: A correction is a new attempt that names the one it corrects
    Given a referral with one "not reached" contact attempt
    When staff record a "reached" contact attempt correcting it
    Then the referral shows 2 contact attempts, latest outcome "reached"
    And the first contact attempt is unchanged
    And the correction names the first contact attempt

  Scenario: A back-dated correction supersedes the attempt it corrects
    Given a referral with one "not reached" contact attempt
    When staff record a "reached" contact attempt correcting it, dated before it
    Then the referral shows 2 contact attempts, latest outcome "reached"

  Scenario: An attempt cannot be edited or deleted
    Given a referral with one "not reached" contact attempt
    When the contact attempt is updated or destroyed
    Then the contact attempt change is refused
    And the first contact attempt is unchanged

  Scenario: Another tenant's attempts are invisible
    Given a referral in tenant "tnt_a" with one contact attempt
    When contact attempts are listed in tenant "tnt_b"
    Then no contact attempts are returned
