# frozen_string_literal: true

Feature: Denial work queue (issue #1302)
  Denied remittances open tenant-scoped work items in the queue their codes name.

  Background:
    Given tenant "tnt_example" with a submitted claim

  Scenario: A denial lands in the queue its codes name
    When remittance denies claim "CLM_DWI_FE_1" with code "CO-197" for "$400.00"
    And I process that remittance
    Then there is one open denial work item in queue "authorization" for tenant "tnt_example"

  Scenario: An unmapped code goes to human review
    When remittance denies claim "CLM_DWI_FE_2" with code "CO-999" for "$400.00"
    And I process that remittance
    Then there is one open denial work item in queue "human_review" for tenant "tnt_example"

  Scenario: Reprocessing the same remittance adds nothing
    When remittance denies claim "CLM_DWI_FE_3" with code "CO-197" for "$400.00"
    And I process that remittance
    And I process that remittance again
    Then there is exactly one denial work item for claim "CLM_DWI_FE_3"

  Scenario: Staff work their own tenant's queue
    Given tenant "tnt_other" has an open denial work item in queue "authorization"
    And staff in tenant "tnt_example" list open denial work items in queue "authorization"
    Then they see only tenant "tnt_example" items oldest first
    And staff "staff_example_1" assigns the listed denial work item to themselves