@external_provider_profile
Feature: External provider profile
  An outside specialist signs in through a federated identity provider. The
  identity (issuer and subject together) maps to an external provider profile,
  a principal separate from staff and patients that holds no names. When the
  mapping cannot be made, the result says whether the system could not
  determine it or determined that there is no profile.

  Background:
    Given tenant "tnt_921_feature" has an external provider profile for issuer "https://idp.example.test/realm-a" and subject "sub-921-feature"

  Scenario: A known identity resolves to its profile
    When the identity with issuer "https://idp.example.test/realm-a" and subject "sub-921-feature" is resolved in tenant "tnt_921_feature"
    Then the identity resolves to that external provider profile

  Scenario: The same subject from another issuer resolves to no profile
    When the identity with issuer "https://idp.example.test/realm-b" and subject "sub-921-feature" is resolved in tenant "tnt_921_feature"
    Then the identity is determined to have no profile

  Scenario: A blank subject could not be determined
    When the identity with issuer "https://idp.example.test/realm-a" and subject "" is resolved in tenant "tnt_921_feature"
    Then the identity could not be determined because the subject is invalid
