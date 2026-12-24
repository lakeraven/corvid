Feature: Staff alternate resource determination when electronic verification is silent
  As a PRC coordinator
  I want to record a payer determination when electronic eligibility returns no answer
  So that alternate resources can be exhausted without treating silence as verification

  Background:
    Given a tenant "tnt_test" with facility "fac_test"
    And a patient "pt_001" with a PRC case
    And a PRC referral "rf_staff_det_001" for that case

  Scenario: Staff not enrolled determination clears Medicaid when electronic verification is silent
    Given today's date is "2025-06-10"
    And all 12 alternate resource checks are created for the referral
    And the eleven non-Medicaid alternate resource checks are current and unavailable
    And the Medicaid alternate resource check exists with status "not_checked"
    And electronic eligibility verification for Medicaid returns no answer
    When I verify the enrollment status
    Then the check status should be "not_checked"
    When staff records a "not_enrolled" alternate resource determination for Medicaid with source "payer_phone_call" and recorder "staff_arc_001" and payer answer date "2025-06-05"
    Then the check status should be "not_enrolled"
    And alternate resources for the referral should be exhausted
    And authorization blockers must not mention determination source or recorder

  Scenario: Stale staff determination fails closed and names Medicaid as a blocker
    Given today's date is "2025-07-01"
    And all 12 alternate resource checks are created for the referral
    And the eleven non-Medicaid alternate resource checks are current and unavailable
    And the Medicaid alternate resource check exists with status "not_checked"
    And staff recorded a "not_enrolled" alternate resource determination for Medicaid with source "payer_phone_call" and recorder "staff_arc_002" and payer answer date "2025-05-31"
    Then alternate resources for the referral should not be exhausted
    And the referral should show authorization blocker "medicaid: not current"

  Scenario: Later electronic active coverage supersedes staff determination and names Medicaid
    Given today's date is "2025-06-10"
    And all 12 alternate resource checks are created for the referral
    And the eleven non-Medicaid alternate resource checks are current and unavailable
    And the Medicaid alternate resource check exists with status "not_checked"
    And staff records a "not_enrolled" alternate resource determination for Medicaid with source "payer_portal" and recorder "staff_arc_003" and payer answer date "2025-06-05"
    And alternate resources for the referral should be exhausted
    And the adapter has eligible coverage for patient "pt_001" for resource type "medicaid"
    When I verify the enrollment status
    Then the check status should be "enrolled"
    And alternate resources for the referral should not be exhausted
    And the referral should show authorization blocker "medicaid: enrolled (coordination of benefits not complete)"
    And one staff alternate resource determination row should exist for Medicaid

  Scenario: Missing determination source is refused and nothing is saved
    Given today's date is "2025-06-10"
    And all 12 alternate resource checks are created for the referral
    And the Medicaid alternate resource check exists with status "not_checked"
    When staff attempt to record a "not_enrolled" alternate resource determination for Medicaid without a source and recorder "staff_arc_004" and payer answer date "2025-06-05"
    Then staff alternate resource determination recording should be refused
    And no staff alternate resource determination should be saved
    And the check status should be "not_checked"

  Scenario: Missing recorder identifier is refused and nothing is saved
    Given today's date is "2025-06-10"
    And all 12 alternate resource checks are created for the referral
    And the Medicaid alternate resource check exists with status "not_checked"
    When staff attempt to record a "not_enrolled" alternate resource determination for Medicaid with source "payer_phone_call" without a recorder and payer answer date "2025-06-05"
    Then staff alternate resource determination recording should be refused
    And no staff alternate resource determination should be saved
    And the check status should be "not_checked"

  Scenario: Staff determination is refused over active electronic enrollment
    Given today's date is "2025-06-10"
    And all 12 alternate resource checks are created for the referral
    And the eleven non-Medicaid alternate resource checks are current and unavailable
    And the Medicaid alternate resource check exists with status "enrolled"
    And the Medicaid alternate resource check was stamped current for authorization
    When staff attempt to record a "not_enrolled" alternate resource determination for Medicaid with source "payer_phone_call" and recorder "staff_arc_005" and payer answer date "2025-06-05"
    Then staff alternate resource determination recording should be refused with ArgumentError
    And no staff alternate resource determination should be saved
    And the check status should be "enrolled"

  Scenario: Staff denied determination with written denial clears Medicaid
    Given today's date is "2025-06-10"
    And all 12 alternate resource checks are created for the referral
    And the eleven non-Medicaid alternate resource checks are current and unavailable
    And the Medicaid alternate resource check exists with status "not_checked"
    When staff records a "denied" alternate resource determination for Medicaid with source "written_denial" and recorder "staff_arc_006" and payer answer date "2025-06-05"
    Then the check status should be "denied"
    And alternate resources for the referral should be exhausted