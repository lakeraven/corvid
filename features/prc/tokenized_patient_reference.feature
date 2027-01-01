@tokenized_patient_reference
Feature: Tokenized patient reference on PRC obligations
  ADR 0003 requires Corvid never persist RPMS patient numbers (DFNs).
  PRC import must vault-tokenize patient references on corvid_prc_obligations.

  Scenario: Resolvable patient number is stored as a vault token
    Given tokenized PRC tenant "tnt_pt_tok_feat_resolved"
    And the vault resolves RPMS patient number "12345" for facility "SEA"
    When I import a tokenized-patient PRC export for obligation "OBL-2001-FEAT-R01" with patient number "12345"
    Then stored PRC obligation "OBL-2001-FEAT-R01" has patient_identifier starting with "pt_"
    And no corvid database table contains the literal patient number "12345"

  Scenario: Unresolvable patient number is stored without a patient reference
    Given tokenized PRC tenant "tnt_pt_tok_feat_unresolved"
    And the vault cannot resolve RPMS patient number "99999"
    When I import a tokenized-patient PRC export for obligation "OBL-2001-FEAT-U01" with patient number "99999"
    Then stored PRC obligation "OBL-2001-FEAT-U01" has a blank patient_identifier
    And the tokenized PRC import report counts 1 unresolved patient

  Scenario: PRC import without a vault adapter is refused
    Given tokenized PRC tenant "tnt_pt_tok_feat_no_vault"
    And Corvid has no vault adapter configured for tokenized PRC import
    When I attempt a tokenized-patient PRC import for obligation "OBL-2001-FEAT-NV1" with patient number "12345"
    Then the tokenized PRC import is refused with reason containing "no vault configured"
    And no PRC obligations were persisted for tokenized PRC import
