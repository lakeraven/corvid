@provider_notice_email
Feature: Provider notice email on authorization
  When a referral is authorized, the receiving organisation's contact receives a
  provider notice email with the sending program, referral reference token, and
  invitation link only. The link is single-use, time-limited, and bound to the
  invited address; redemption happens only after the host application's sign-in.

  Background:
    Given provider notice email is enabled for tenant "tnt_provider_notice"
    And a synthetic patient with distinctive clinical data exists for provider notice tests
    And an authorized PRC referral exists for provider notice delivery

  Scenario: The email holds no patient data
    When the provider notice delivery job has run
    Then the provider notice email subject and body contain only program reference and link
    And the provider notice email contains none of the synthetic patient identifiers

  Scenario: A used link grants nothing
    Given a provider notice email was sent to "receiving@example.test"
    When the signed-in contact redeems the provider notice link once
    And the signed-in contact attempts to redeem the provider notice link again
    Then the second provider notice redemption is refused