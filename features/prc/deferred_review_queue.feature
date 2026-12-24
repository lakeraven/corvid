# frozen_string_literal: true

Feature: Deferred review queue when funds free up
  As a PRC coordinator
  I want deferred referrals offered for re-review when a fund's balance rises
  So that highest medical priority care is reconsidered first without automatic authorization

  Background:
    Given a tenant "tnt_drvq" with facility "F-01"

  Scenario: Freed funds bring back the highest priority first
    Given deferred referrals on fund "F-01": priority 2 for 900.00 and priority 1 for 700.00
    When 1000.00 is deobligated on "F-01"
    Then the review queue lists the priority 1 referral first

  Scenario: Nothing is authorized automatically
    Given a deferred referral with no medical priority
    When the review queue is produced
    Then no referral changes status

  Scenario: Missing priority is listed last
    Given a deferred referral with no medical priority
    When the review queue is produced
    Then it is listed last with reason "priority not recorded"
