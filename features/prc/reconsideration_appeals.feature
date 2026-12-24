@reconsideration_appeals
Feature: Reconsideration and appeals
  A denied applicant may ask for reconsideration or appeal through Area and
  Director levels. Each step records its deadline from notice receipt, accepts
  late requests for decider review when receipt is known, and never refuses as
  late when receipt is unknown.

  Scenario: New information goes to reconsideration
    Given a denied referral whose denial notice was received on 2027-02-01
    When the applicant asks for review on 2027-02-20 with new information
    Then a reconsideration is opened with deadline 2027-03-03

  Scenario: No new information goes to the Area level
    Given a denied referral whose denial notice was received on 2027-02-01
    When the applicant asks for review without new information
    Then an Area appeal is opened

  Scenario: An affirmed decision offers the next level
    Given a denied referral with an affirmed Area appeal and notice received on 2027-04-01
    Then the decision notice names a Director appeal with a deadline of 2027-05-01

  Scenario: Unknown receipt is not late
    Given a denied referral whose denial notice receipt date is not recorded
    When the applicant asks for review
    Then the request is accepted and its deadline is "could not determine"

  Scenario: The Director's decision is final
    Given a denied referral with an open Director appeal
    When the Director appeal is decided with outcome affirmed
    Then the notice offers no further appeal
