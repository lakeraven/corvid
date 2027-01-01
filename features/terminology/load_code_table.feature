@terminology_scb_load
Feature: Load IHS Standard Code Book tables into the terminology server
  Corvid parses a local delimited export and publishes a FHIR CodeSystem when every row is valid.

  Background:
    Given an SCB load stub terminology server
    And SCB rake tasks are loaded

  Scenario: Valid synthetic tribe table publishes four concepts with one retired
    Given a synthetic SCB tribe table file with three active and one inactive row
    And the SCB terminology server accepts CodeSystem PUT requests
    When I run corvid terminology load for table "tribe"
    Then the SCB load exits successfully
    And the SCB load report shows table "tribe" with 4 source rows 4 loaded concepts and 0 rejected rows
    And the SCB load result is "published"
    And the terminology server received an SCB CodeSystem with 4 concepts and 1 retired concept
    And the published SCB CodeSystem version is the file SHA-256
    And the SCB CodeSystem GET search used no-cache and matching url and version
    And the SCB CodeSystem PUT used Prefer return representation

  Scenario: Reloading the identical file after a successful load is unchanged with no second PUT
    Given a synthetic SCB tribe table file with three active and one inactive row
    And the SCB terminology server accepts CodeSystem PUT requests
    And the table was already loaded
    When I run corvid terminology load for table "tribe"
    Then the SCB load exits successfully
    And the SCB load result is "unchanged"
    And exactly one SCB CodeSystem PUT request reached the terminology server across both loads

  @terminology_scb_load_refusal
  Scenario Outline: Refused tables are not published
    Given an SCB table file for slug "tribe" with defect "<defect>"
    And the SCB terminology server accepts CodeSystem PUT requests
    When I run corvid terminology load for table "tribe"
    Then the SCB load exits with failure
    And the SCB load result is "refused"
    And the SCB load report mentions refusal "<reason>"
    And the terminology server received no HTTP requests for SCB load

    Examples:
      | defect              | reason            |
      | html page           | html_page         |
      | missing code column | missing_column    |
      | duplicate code      | duplicate_code    |
      | short row           | field_count       |

  Scenario: Server error after a valid table leaves prior version and fails closed
    Given a synthetic SCB tribe table file with three active and one inactive row
    And the SCB terminology server answers CodeSystem PUT with HTTP 500
    When I run corvid terminology load for table "tribe"
    Then the SCB load exits with failure
    And the SCB load result is "could-not-publish (http_error)"
    And the SCB load report shows loaded concepts 0

  Scenario: PUT HTTP 200 without CodeSystem echo fails closed as outcome unknown
    Given a synthetic SCB tribe table file with three active and one inactive row
    And the SCB terminology server answers CodeSystem PUT with HTTP 200 OperationOutcome
    When I run corvid terminology load for table "tribe"
    Then the SCB load exits with failure
    And the SCB load result is "could-not-publish (outcome_unknown)"
    And the SCB load report shows loaded concepts 0