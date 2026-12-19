@referral_return_items
Feature: Orders and documents an outside provider sends back on a referral
  A referral holds return items: each order or document the outside provider
  sends back for it. An item is received only when a source document is
  attached and a person matched it to the referral on two identifiers. Return
  items attach to any referral whatever pays; no PRC state, eligibility or
  authorization is read or required.

  Background:
    Given tenant "tnt_example" with a referral for patient "RIVER,MORGAN" to "EXAMPLE RHEUMATOLOGY"
    And the referral's fulfilment shows the visit was delivered

  Scenario: A faxed order is matched and received
    Given a fax from "EXAMPLE RHEUMATOLOGY" containing a lab order for "RIVER,MORGAN"
    When staff attach it to the referral and confirm the match by name and date of birth
    Then the referral has a return item of kind "order" with status "received" and the fax attached

  Scenario Outline: The loop works the same whatever pays
    Given the referral's payer is <payer>
    And a fax with a lab order for "RIVER,MORGAN" is matched to the referral by two identifiers
    Then the referral has a return item of kind "order" with status "received"
    Examples:
      | payer                              |
      | "EXAMPLE HEALTH PLAN"              |
      | "EXAMPLE STATE MEDICAID"           |
      | "EXAMPLE EMPLOYER PLAN"            |
      | the PRC program of "Example Tribe" |
      | none (self-pay)                    |

  Scenario: Everyone gets the same answer
    Given the referral has a received order item
    When the clinic front desk, the referral API and the patient status view are asked whether the order arrived
    Then all three answer "received" with the same received time

  Scenario: A sender's notice makes the missing item visible
    Given "EXAMPLE RHEUMATOLOGY" reports that it faxed a lab order for the referral
    When staff log it as expected
    Then the referral has a return item of kind "order" with status "expected"
    And the referral API answers "expected, not received"

  Scenario: An unmatched fax is not receipt (fail closed)
    Given a fax from "EXAMPLE RHEUMATOLOGY" that names "RIVER,MORGAN" but carries no second identifier
    When staff try to mark it received on the referral
    Then the item stays "expected"
    And the referral API answers "not received", never "received"

  Scenario: A wrong-patient document is rejected, not attached
    Given a fax whose order is for a different patient than the referral
    When staff reject it with reason "wrong patient"
    Then no return item on the referral shows "received"
    And the rejection reason "wrong patient" is recorded
