@decision_clock
Feature: PRC referral decision clock
  As a program administrator
  I need referrals flagged when decisions exceed the configured decision time
  So that overdue undecided referrals are visible and decision duration is reported by fiscal year

  Background:
    Given a tenant "tnt_dc_feat" with facility "fac_dc_feat"
    And decision time for PRC is 14 days in time zone "America/Denver"

  Scenario: Undecided referral past decision time is flagged overdue
    Given a PRC referral "rf_feat_overdue" submitted on 2001-04-06
    When the decision clock is evaluated on 2001-04-21
    Then the decision clock status should be "decision overdue"
    And the decision clock should show overdue by 1 day

  Scenario: Denied after twenty days counts as late in the decision-time report
    Given a PRC referral "rf_feat_late" submitted on 2001-04-06
    And the referral is denied on 2001-04-26
    When the fiscal year 2001 decision-time report is run on 2001-04-26
    Then the report should count the referral as decided late with 20 elapsed days

  Scenario: Missing decision time configuration is not treated as on time
    Given decision time is not configured for PRC
    And a PRC referral "rf_feat_nocfg" submitted on 2001-04-06
    When the decision clock is evaluated on 2001-04-10
    Then the decision clock status should be "decision time not configured"
    And the decision clock should not be on time
