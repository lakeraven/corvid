Feature: CHR program templates
  As a Community Health Representative program coordinator
  I need CHR programs to start from built-in program templates
  So that every new CHR enrollment gets the same milestone ladder, and an
  unknown template is refused rather than silently creating an empty program

  Background:
    Given a tenant "tnt_chr_test" with facility "fac_chr_a"

  Scenario: The three CHR program templates are registered out of the box
    Then the program registry should include "chr_diabetes_prevention"
    And the program registry should include "chr_elder_care"
    And the program registry should include "chr_maternal_health"
    And the CHR template codes should be exactly "chr_diabetes_prevention, chr_elder_care, chr_maternal_health"

  Scenario: Creating a maternal health case seeds its milestones from the template
    When I create an "chr_maternal_health" case for patient "pt_chr_001" anchored on "2026-03-02"
    Then a program case should exist for patient "pt_chr_001" with type "chr_maternal_health"
    And the case milestones should match the "chr_maternal_health" template anchored on "2026-03-02"

  Scenario: An unknown template name is rejected as could-not-determine and creates no case
    When I try to create a case for patient "pt_chr_002" from template "chr_not_a_template"
    Then the template should be rejected as could not determine
    And no case should exist for patient "pt_chr_002"

  Scenario: Asking for TB as a CHR template answers determined-no
    When I look up CHR template "tb"
    Then the CHR template lookup should answer "determined_no" with reason "not_a_chr_template"
