Feature: Facility CBSA locality for OPPS overpayment analysis
  As a PRC overpayment analyst
  I need outpatient repricing to resolve the facility ZIP's CBSA and record it on the analysis
  So that persisted analyses show the wage area that was applied today (NATIONAL) while CBSA
  pricing awaits a labor-share methodology decision

  Background:
    Given a tenant "tnt_test" with facility "fac_test"
    And CMS OPPS rates for calendar year 2009 are loaded for APC "5071"
    And CMS IPPS wage indexes for fiscal year 2009 include CBSA "13740" at wage index 0.8961
    And the PRC procedure dictionary maps "OUTPATIENT_CBSA_BDD" to APC "5071" and HCPCS "12345"

  Scenario: Rural tribal facility ZIP resolves to a low-wage CBSA
    Given a zip-to-CBSA crosswalk CSV for fiscal year 2009:
      | zip   | cbsa  |
      | 88101 | 13740 |
    When I import the zip-to-CBSA crosswalk for fiscal year 2009 with release label "bdd_synthetic"
    And the PRC facility dictionary maps code "RTF" to ZIP "88101"
    When I import a PRC outpatient obligation for facility "RTF" on "2009-05-04"
    And I reanalyze PRC obligations for tenant "tnt_test"
    Then the latest overpayment analysis for obligation "OBL-CBSA-BDD" should have medicare equivalent 1780.65
    And the latest overpayment analysis notes for obligation "OBL-CBSA-BDD" should include "CBSA 13740"
    And the latest overpayment analysis notes for obligation "OBL-CBSA-BDD" should include "not applied"

  Scenario: Facility ZIP with no crosswalk row uses NATIONAL fallback
    And the PRC facility dictionary maps code "SEA" to ZIP "98101"
    When I import a PRC outpatient obligation for facility "SEA" on "2009-05-04"
    And I reanalyze PRC obligations for tenant "tnt_test"
    Then the latest overpayment analysis for obligation "OBL-CBSA-BDD" should have medicare equivalent 1780.65
    And the latest overpayment analysis notes for obligation "OBL-CBSA-BDD" should include "NATIONAL fallback"
    And the latest overpayment analysis notes for obligation "OBL-CBSA-BDD" should include "no CBSA crosswalk row"
