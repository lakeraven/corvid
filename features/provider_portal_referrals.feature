@provider_portal_referrals
Feature: Provider organisation referral actions
  Referrals addressed to a receiving organisation are listed and updated only
  for that organisation. Another organisation's referral answers not found.

  Scenario: An organisation sees only its referrals
    Given referrals addressed to organisations "org_a" and "org_b"
    When "org_a" lists its referrals
    Then only "org_a" referrals are listed

  Scenario: Recording seen reports delivery
    Given referrals addressed to organisations "org_a" and "org_b"
    When "org_a" records a referral as seen on 2027-01-20
    Then a fulfilment report "delivered" from the receiving specialist is recorded

  Scenario: Another organisation's referral is not found
    Given referrals addressed to organisations "org_a" and "org_b"
    When "org_a" opens a referral addressed to "org_b"
    Then the answer is not found