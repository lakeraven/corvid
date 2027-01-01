@referral_follow_up
Feature: Referral follow-up
  Staff record outreach follow-ups on a PRC referral with coded channel,
  outcome, and optional appointment and barriers. Notes are vault tokens only.
  Follow-ups are append-only and never move the referral's status or fulfilment.

  Scenario: A confirmed reached contact with an appointment is recorded and the referral is unchanged
    Given a PRC referral with no follow-ups
    When staff record a confirmed "reached" portal follow-up with appointment 2001-04-02
    Then one referral follow-up is saved for the referral
    And the referral status and fulfilment are unchanged by the follow-up

  Scenario: An outreach_app result with no confirmer is refused and nothing changes
    Given a PRC referral with no follow-ups
    When an outreach_app follow-up is recorded with no confirming person
    Then no referral follow-up is saved
    And the referral status and fulfilment are unchanged by the follow-up

  Scenario: A reached outcome on a cancelled referral is recorded and it stays cancelled
    Given a cancelled PRC referral with no follow-ups
    When staff record a confirmed "reached" staff call follow-up contacted on 2001-03-17
    Then one referral follow-up is saved for the referral
    And the referral status is cancelled