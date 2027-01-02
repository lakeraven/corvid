Feature: Open work on an authorized referral

  Background:
    Given an authorized referral for synthetic patient "P-1" to a receiving specialist

  Scenario: No care report yet
    When no care delivery report has been recorded
    Then the referral's care delivery status is awaiting report
    And the referral is not billable for delivered care

  Scenario: The specialist reports care delivered
    When the receiving specialist reports the care as delivered
    Then the care delivery status is delivered
    And the referral is still authorized

  Scenario: A later report supersedes an earlier one
    Given the specialist reported the care as not delivered
    When the specialist later reports it as delivered
    Then the care delivery status is delivered
    And both reports are kept in order

  Scenario: A task names who acts next
    When a task "Call patient to reschedule" is assigned to synthetic staff member "S-1" on the referral
    Then the referral shows an open task assigned to "S-1"
    And the referral is still authorized with care awaiting report

  Scenario: Completing the task changes nothing else
    Given that task is open
    When "S-1" completes the task
    Then the referral's status and care delivery status are unchanged

  Scenario: An earlier-dated report recorded afterwards does not supersede
    Given the specialist reported on 2001-03-18 that the care was not delivered
    When a report dated 2001-03-17 saying the care was delivered is recorded afterwards
    Then the care delivery status is not delivered
    And the referral is not billable for delivered care
