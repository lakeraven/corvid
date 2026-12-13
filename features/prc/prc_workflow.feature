Feature: Service Request PRC Authorization Workflow
  As a PRC case manager
  I want service requests to track workflow state
  So I can monitor authorization progress

  Background:
    Given a tenant "tnt_test" with facility "fac_test"
    And a patient "pt_001" with a PRC case
    And a PRC referral "rf_wf_001" for that case

  Scenario: Service request transitions through eligibility review
    Given a service request in "submitted" workflow state
    When the request enters "eligibility_review" workflow state
    Then the service request status should be "active"
    And the SLA should be set to 1 day

  Scenario: Service request is authorized
    Given a service request in "committee_review" workflow state
    When the request workflow state changes to "authorized"
    Then the service request status should be "active"
    And the authorization should expire in 180 days
    And the status history should show the transition

  Scenario: Service request is denied
    Given a service request in "committee_review" workflow state
    When the request workflow state changes to "denied"
    Then the service request status should be "cancelled"
    And the status history should show the denial

  Scenario: SLA monitoring shows overdue requests
    Given a service request in "eligibility_review" workflow state
    And the SLA due date has passed
    Then the request should be flagged as overdue

  Scenario: Reviewer assignment is tracked by practitioner token
    Given a service request in "eligibility_review" workflow state
    When I assign reviewer "pr_01HK8B7Z9XCQVG3F8N5K0R4MWC"
    Then the current activity code should be "assigned_to_reviewer"
    And the assigned reviewer identifier should be "pr_01HK8B7Z9XCQVG3F8N5K0R4MWC"
    And the current activity should read "Assigned to reviewer"
    And the current activity text should hold no token
    And the status history should record the assignment

  Scenario: Assigning a reviewer by a bare IEN is refused
    Given a service request in "eligibility_review" workflow state
    When I try to assign reviewer "456"
    Then the reviewer assignment should be refused without repeating "456"
    And no reviewer assignment should be stored

  Scenario: Free text cannot be written as the current activity
    Given a service request in "eligibility_review" workflow state
    When I try to write the current activity text "Assigned to reviewer 456"
    Then the write should be refused as an unknown attribute
    And no reviewer assignment should be stored

  Scenario: Authorization expiration
    Given an authorized service request from 181 days ago
    Then the authorization should be expired
