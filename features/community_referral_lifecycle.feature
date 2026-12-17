@community_referral
Feature: Community referral lifecycle
  Tenant-scoped community referrals move only through allowed transitions
  with an append-only history (corvid#411).

  Scenario: Happy path through outcome recorded
    Given tenant "tnt_411" has an initiated community referral "rf_411_feat"
    When staff transition the referral to "accepted" at "2026-03-02T15:01:00Z"
    And staff transition the referral to "scheduled" at "2026-03-02T16:00:00Z"
    And staff transition the referral to "delivered" at "2026-03-02T17:00:00Z"
    And staff transition the referral to "outcome_recorded" at "2026-03-02T18:00:00Z"
    Then the referral status is "outcome_recorded"
    And the referral has 5 history rows in order

  Scenario: Skipping from initiated to delivered is refused
    Given tenant "tnt_411" has an initiated community referral "rf_411_skip"
    When staff attempt to transition the referral to "delivered" at "2026-03-02T16:00:00Z"
    Then the transition is refused
    And the referral status is "initiated"
    And the referral has 1 history row