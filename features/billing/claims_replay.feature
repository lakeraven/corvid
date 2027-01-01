@claims_replay @billing
Feature: PRC claims replay
  Replay previously paid PRC obligations against Corvid pricing without mutating source data.

  Background:
    Given claims replay tenant "tnt_example" with facility "SEA"
    And the claims replay PFS rate for CPT 99213 is prepared for service date 2001-03-17
    And claims replay has an unrelated synthetic CAH registry row effective 2000-01-01

  Scenario: OB-0001 paid above Corvid allowed cites the CMS release
    Given claims replay obligation "OB-0001" was paid 180.00 for procedure OFFICE_VISIT_EST on 2001-03-17
    When I run claims replay for tenant "tnt_example" federal fiscal year 2001
    Then the claims replay row for "OB-0001" shows paid "180.00" and allowed "120.00"
    And the claims replay row for "OB-0001" shows difference "60.00"
    And the claims replay row for "OB-0001" cites rate release "cms_pfs_fy2001_example"
    And the claims replay pricing check for "OB-0001" is "hold: paid_above_allowed"

  Scenario: OB-0002 missing fee schedule rate for the service year is not priced
    Given claims replay obligation "OB-0002" was paid 180.00 for procedure OFFICE_VISIT_EST on 2001-03-17
    And claims replay has no PFS rate for calendar year 2001 for CPT 99213
    When I run claims replay for tenant "tnt_example" federal fiscal year 2001
    Then the claims replay row for "OB-0002" cannot determine allowed with reason "no rate for year"
    And the claims replay summary lists 1 claim as not priced
    And the claims replay summary total allowed is empty

  Scenario: OB-0003 inpatient stay priced only by stub provider is not adjudication-grade
    Given claims replay obligation "OB-0003" was paid 42000.00 for inpatient procedure HIP_REPLACE_THR on 2001-03-17
    When I run claims replay for tenant "tnt_example" federal fiscal year 2001
    Then the claims replay row for "OB-0003" cannot determine allowed with reason "pricing not adjudication-grade"
    And the claims replay summary lists 1 claim as not priced

  Scenario: Replay does not create or change obligations payments or batches
    Given claims replay obligation "OB-0004" was paid 180.00 for procedure OFFICE_VISIT_EST on 2001-03-17
    And claims replay payment surface checksums are recorded
    When I run claims replay for tenant "tnt_example" federal fiscal year 2001
    Then claims replay payment surface checksums are unchanged

  Scenario: Replay output never includes patient identifiers
    Given claims replay obligation "OB-0005" was paid 180.00 for procedure OFFICE_VISIT_EST on 2001-03-17
    When I run claims replay for tenant "tnt_example" federal fiscal year 2001
    Then the claims replay CSV export has no patient identifier columns
    And the claims replay JSON export has no patient identifier fields

  Scenario: Blank vendor_id cannot price because CAH status is unknown
    Given claims replay obligation "OB-CAH-BLANK-VENDOR" was paid 180.00 for procedure OFFICE_VISIT_EST on 2001-03-17 with vendor_id ""
    When I run claims replay for tenant "tnt_example" federal fiscal year 2001
    Then the claims replay row for "OB-CAH-BLANK-VENDOR" cannot determine allowed with reason "CAH status unknown: missing vendor_id"
    And the claims replay summary lists 1 claim as not priced

  Scenario: Empty CAH registry cannot price because CAH status is unknown
    Given claims replay CAH registry is empty
    And claims replay obligation "OB-CAH-EMPTY-REG" was paid 180.00 for procedure OFFICE_VISIT_EST on 2001-03-17
    When I run claims replay for tenant "tnt_example" federal fiscal year 2001
    Then the claims replay row for "OB-CAH-EMPTY-REG" cannot determine allowed with reason "CAH status unknown: missing CAH registry"
    And the claims replay summary lists 1 claim as not priced

  Scenario: Whitespace-padded CAH vendor_id is not adjudication-grade
    Given claims replay CAH facility "991001" is effective from 2000-01-01
    And claims replay obligation "OB-CAH-WS" was paid 180.00 for procedure OFFICE_VISIT_EST on 2001-03-17 with vendor_id " 991001 "
    When I run claims replay for tenant "tnt_example" federal fiscal year 2001
    Then the claims replay row for "OB-CAH-WS" cannot determine allowed with reason "pricing not adjudication-grade"
    And the claims replay summary lists 1 claim as not priced

  Scenario: CCN claim matches NPI-only CAH listing via crosswalk and is not priced
    Given claims replay CAH facility NPI "1888888881" is effective from 2000-01-01
    And claims replay NPI CCN crosswalk from NPI "1888888881" to CCN "451399" is effective from 2000-01-01
    And claims replay obligation "OB-CAH-NPI-ONLY" was paid 180.00 for procedure OFFICE_VISIT_EST on 2001-03-17 with vendor_id "451399"
    When I run claims replay for tenant "tnt_example" federal fiscal year 2001
    Then the claims replay row for "OB-CAH-NPI-ONLY" cannot determine allowed with reason "pricing not adjudication-grade"
    And the claims replay summary lists 1 claim as not priced
    And the claims replay summary total allowed is empty

  Scenario: NPI-only CAH listing without crosswalk blocks unrelated claims
    Given claims replay CAH facility NPI "1666666661" is effective from 2000-01-01
    And claims replay obligation "OB-CAH-LISTING-BLOCK" was paid 180.00 for procedure OFFICE_VISIT_EST on 2001-03-17 with vendor_id "990001"
    When I run claims replay for tenant "tnt_example" federal fiscal year 2001
    Then the claims replay row for "OB-CAH-LISTING-BLOCK" cannot determine allowed with reason "CAH status unknown: missing CCN for an NPI-only CAH listing"
    And the claims replay summary lists 1 claim as not priced
