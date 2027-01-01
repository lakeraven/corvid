@provider_census
Feature: Provider census from admit and discharge events
  A tenant-scoped census lists patient stays for a provider on a date. Patient
  and coverage references are vault tokens; raw ADT payloads are never stored.

  Scenario: Admit lists the stay on the provider census for that date
    Given census tenant "tnt_1163" with no census rows
    When an admit event is applied for stay "stay-001" provider "prov-tok-1" facility "FAC-A" unit "3W" on 2001-03-17
    Then the provider census for "prov-tok-1" on 2001-03-17 lists stay "stay-001"

  Scenario: After discharge the stay is absent from the census on the next day
    Given census tenant "tnt_1163" with stay "stay-001" admitted on 2001-03-17 for provider "prov-tok-1"
    When a discharge event is applied for stay "stay-001" on 2001-03-20
    Then the provider census for "prov-tok-1" on 2001-03-20 lists stay "stay-001"
    And the provider census for "prov-tok-1" on 2001-03-21 does not list stay "stay-001"

  Scenario: Unknown event type or missing stay identifier is refused
    Given census tenant "tnt_1163" with no census rows
    When census event type "A99" is applied for stay "stay-001"
    Then the census event is refused with reason unknown_event_type
    And no census row is stored
    When a discharge event is applied for stay ""
    Then the census event is refused with reason missing_stay_identifier
    And no census row is stored

  Scenario: Applying a census event without tenant context raises before any write
    Given no census tenant is set
    When an admit event is applied for stay "stay-001" provider "prov-tok-1" facility "FAC-A" unit "3W" on 2001-03-17
    Then census apply raises missing tenant before any census write