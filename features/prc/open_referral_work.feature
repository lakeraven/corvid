@open_referral_work
Feature: Open referral work
  An authorized PRC referral stays open until someone outside the engine
  reports whether the care happened. Work still owed on it is a task with
  an assignee, so staff can see who acts next without closing the referral.

  Background:
    Given a tenant "tnt_open_work" with facility "fac_open_work"
    And an authorized PRC referral "rf_open_work_001" for patient "pt_open_work_001"

  Scenario: An authorized referral with no care report is awaiting a report
    Then the referral's care delivery status should be "awaiting_report"
    And the referral should not be billable for delivered care

  Scenario: A receiving specialist's delivered report leaves the referral authorized
    When the receiving specialist reports the care as "delivered" on 2001-04-02
    Then the referral's care delivery status should be "delivered"
    And the referral should be billable for delivered care
    And the referral status should be "authorized"

  Scenario: A later report supersedes an earlier one and both are kept
    Given the receiving specialist reported the care as "delivered" on 2001-04-02
    When staff report the care as "not_delivered" on 2001-04-03
    Then the referral's care delivery status should be "not_delivered"
    And the referral should have 2 care delivery reports

  Scenario: A task on the referral names who acts next while it stays open
    When a task "Confirm the appointment date with the specialist" is assigned to practitioner "pr_open_work_101" on the referral
    Then the referral should have 1 incomplete task
    And the referral's incomplete task should be assigned to practitioner "pr_open_work_101"
    And the referral status should be "authorized"
    And the referral's care delivery status should be "awaiting_report"

  Scenario: Completing the referral's task does not change the referral
    Given a task "Confirm the appointment date with the specialist" is assigned to practitioner "pr_open_work_101" on the referral
    When that task is completed
    Then the referral should have 0 incomplete tasks
    And the referral status should be "authorized"
    And the referral's care delivery status should be "awaiting_report"
