# Contrived scenarios with fictional data only. No real patient, clinic or tribe.
#
# Each audit finding type (F1a to F17) is exercised by at least one scenario.
# Sources: F1-F8 are the failure types the HHS OIG 2020 PRC claims audit lists;
# F9-F17 are Lakeraven judgment from PRC rules and Corvid's audit design.
# Reconcile against a program's own audit reports.
#
# Every scenario states the required behaviour, including where Corvid falls
# short today. Tags record today's state against main:
#   @expected_pass  Corvid does this today.
#   @partial        Corvid does part of it; the comment names what is missing.
#   @expected_gap   Not built; the comment names the issue that builds it.
# The feature is @wip until step definitions exist, so CI skips it.
@wip
Feature: Purchased/Referred Care fails an audit in known ways, and the system catches each one

  Background:
    Given a fictional clinic "Riverbend Health Center" running a PRC program
    And a fictional patient "Pat Example" born 1970-01-01
    And the PRC fiscal year budget is $500,000 with priority levels 1 to 4
    And the program decides referrals within 14 days, sends a denial notice within 10 days and pays a clean claim within 30 days

  # ---------------------------------------------------------------
  Rule: Case 1 - An incomplete eligibility file never reaches authorization
  # ---------------------------------------------------------------

    Background:
      Given a referral for "Pat Example" to a cardiologist with a service date of 2026-03-10

    @F1 @F1a @F1b @F1c @F1d @F1e @F1f @F4 @expected_pass
    Scenario Outline: A file missing any one item is held, and the item is named
      Given the eligibility file is complete except for <item>
      When the referral is reviewed for authorization
      Then the referral is held as "eligibility not documented"
      And the missing item is listed as "<listed as>"
      And the referral cannot be authorized, so no purchase order can be issued

      Examples:
        | finding | item                                                               | listed as                                    |
        | F1a     | a signed PRC application                                           | application                                  |
        | F1b     | identification                                                     | identification                               |
        | F1c F4  | insurance information or a statement that the patient is uninsured | insurance or alternate resource information |
        | F1d     | proof of residence within the service area                         | residency                                    |
        | F1e     | tribal enrollment or descendancy documentation                     | enrollment                                   |
        | F1      | documentation of clinical necessity                                | clinical necessity                           |
        | F1f     | a manager's sign-off, recorded by someone other than the preparer  | management approval                          |

    @F1 @expected_pass
    Scenario: A complete file records each document and moves on
      Given the file has application, identification, insurance information, residency, enrollment, clinical necessity and management approval
      When the referral is reviewed
      Then eligibility is recorded as documented, with each document, its source and its date
      And the referral may proceed to alternate-resource and medical-priority review
      When any eligibility item is later withdrawn
      Then the management approval is void and the referral returns to eligibility review

  # ---------------------------------------------------------------
  Rule: Case 2 - A late out-of-area emergency is caught on every clock
  # ---------------------------------------------------------------

    # Gap today. Corvid stores one emergency time and measures lateness against
    # the current time, so it cannot say "late by 31 hours", an on-time notice
    # later reads late, and a late notice does not block authorization (#1237).
    # No emergency exception to residency (#414, #535). No decision clock (#1238).
    @F1 @F3 @F5 @expected_gap
    Scenario: An out-of-area emergency notified late and decided late
      Given "Pat Example" is treated at an emergency department outside the service area from 2026-04-02 02:00
      And the facility notified the clinic on 2026-04-06 09:00
      When the notification is received
      Then geographic eligibility is evaluated against the emergency exception, and the decision records which rule was applied
      And the notification is recorded as late by 31 hours past the 72-hour window
      And it is still recorded as late by 31 hours when read on 2026-06-01
      And the referral is flagged "late notification"
      And the referral cannot be authorized until a reviewer records a reason and decides the exception
      When no approval or denial is recorded by 2026-04-21
      Then the referral is flagged "decision overdue" by 1 day
      And the overdue interval is recorded for reporting

    # Gap today: the window is a site setting with no patient-based rule (#542, blocked by #1237).
    @F3 @expected_gap
    Scenario Outline: The notification window depends on the patient
      Given a notified emergency admission for "Pat Example", who is <status>
      And the facility notified the clinic 20 days after admission
      When the notification is received
      Then it is recorded as <timeliness>

      Examples:
        | status                 | timeliness                        |
        | recorded as disabled   | on time under the 30-day window   |
        | aged 75                | on time under the 30-day window   |
        | neither                | late under the 72-hour window     |

  # ---------------------------------------------------------------
  Rule: Case 3 - Authorization names every reason the program cannot yet pay
  # ---------------------------------------------------------------

    # Partial today. Corvid blocks authorization on uncoordinated insurance (F4).
    # Priority is set automatically from urgency with no recorded review (#1241).
    # The funds check is never called at authorization and ignores priority (#1239, #480).
    @F2 @F4 @F12 @partial
    Scenario: A low-priority referral for an insured patient, with funds held for higher priority
      Given "Pat Example" has active private insurance that has not been billed or coordinated
      And a priority 4 referral estimated at $5,500 whose priority was set automatically and never reviewed
      And remaining funds are $6,000, of which $5,000 is held for an expected priority 1 referral
      When authorization is attempted
      Then the referral is not authorized
      And the blockers are:
        | blocker                                                        | finding |
        | private_insurance: enrolled (coordination of benefits not complete) | F4 |
        | medical priority not reviewed                                  | F2      |
        | funds held for higher priority: $6,000 remaining, $5,000 held   | F12     |
      When the insurer's coordination is recorded and a reviewer confirms priority 4 with a rationale
      Then the referral is deferred under the funds-availability rule, citing the remaining and held amounts
      And PRC is recorded as payor of last resort

    # Gap today: an unknown budget reads as $0 remaining (#1239).
    @F12 @expected_gap
    Scenario: An unknown budget is not read as an empty one
      Given the budget source returns no data
      When authorization is attempted for a priority 1 referral
      Then the referral is not authorized
      And the result reads "funds could not be determined", not "funds exhausted"

  # ---------------------------------------------------------------
  Rule: Case 4 - A claim for authorized care is checked before any payment
  # ---------------------------------------------------------------

    Background:
      Given an approved referral for "Pat Example" to an orthopedic surgeon for a consultation, authorized at $4,000

    # Partial today. Corvid's outbound claim scrubber rejects missing fields, but
    # there is no intake for claims sent to the program (#1235, #1000, #1001).
    @F7 @partial
    Scenario: A claim missing required fields is rejected, not accepted
      Given a claim arrives for the referral with no service date and no provider identifier
      When the claim is submitted
      Then it is rejected with "service date" and "provider identifier" named as missing
      And it does not enter the payment queue

    # Gap today for claims sent to the program (#1235). Partial pieces:
    # alternate resources gate authorization (F4); the outbound scrubber finds
    # duplicates (F11); a provider credential record exists but gates nothing (F14);
    # an outbound claim naming a referral not found at its facility skips its gate (F17, #1240).
    @F4 @F10 @F11 @F14 @F16 @F17 @expected_gap
    Scenario Outline: A claim is held for each reason it must not be paid
      Given a claim for the referral where <condition>
      When the claim is adjudicated
      Then <held part> is held with reason "<reason>"
      And nothing is paid for <held part> until <release>

      Examples:
        | finding | condition                                                                 | held part          | reason                               | release                                              |
        | F4      | the claim was sent to the clinic and the insurer's explanation of benefits is not on file | the claim | primary payer not billed       | the insurer's explanation of benefits is on file     |
        | F10     | the claim adds a surgical procedure to the authorized consultation       | the surgical line  | not authorized                       | an authorization covers it; the consultation line is paid |
        | F11     | a claim for the same patient, provider, service date and amount was already paid | the claim  | possible duplicate                   | a reviewer shows it is not a duplicate               |
        | F14     | the surgeon is not an enrolled Medicare provider on the date of service  | the claim          | provider not eligible for payment    | the provider's eligibility is recorded               |
        | F16     | a laboratory test was done outside while the service-unit lab was operating | the laboratory line | direct care available             | a named reviewer records a justification             |
        | F17     | the referral was recorded under another clinic's program                 | the claim          | referral belongs to another program  | the referral attribution is corrected                |

    # Partial today. The Medicare-Like Rate engine prices services and reports
    # savings, but nothing applies it when a claim is paid (#618). No payment
    # clock (#1245).
    @F9 @F6 @partial
    Scenario: A clean claim is paid at the Medicare-Like Rate, on time
      Given a complete claim received on 2026-05-01 for the authorized consultation
      And the surgeon billed $9,200
      And the Medicare-Like Rate for the billed services is $3,850
      When the claim is repriced
      Then the allowed amount is $3,850
      And the $5,350 difference is shown as a repricing adjustment
      When no payment is released by 2026-06-15
      Then the claim is flagged "payment overdue" by 15 days

    @F9 @expected_pass
    Scenario: A claim already paid at billed charges is found overpaid
      Given the claim was paid $9,200
      And the Medicare-Like Rate for the billed services is $3,850
      When the paid claim is audited against the Medicare-Like Rate
      Then an overpayment of $5,350 is reported with the claim, the rule, the rate source and its confidence

  # ---------------------------------------------------------------
  Rule: Case 5 - A referral is followed until it closes, and a denial is noticed on time
  # ---------------------------------------------------------------

    # Gap today. A referral can sit with no age or owner (#642); "awaiting report"
    # exists with no overdue flag or owner (#857, #1004).
    @F8 @F13 @expected_gap
    Scenario: A dermatology referral drifts after approval
      Given a referral for "Pat Example" to a dermatologist, approved 2026-06-01
      When the referral has had no status change for 45 days
      Then it appears on a stalled-referral list with its age
      Given the visit occurred on 2026-06-20
      And no report has come back by 2026-07-20
      When the open referrals are reviewed
      Then the referral is shown as "report overdue"
      And a named staff member owns the follow-up
      And the referral is not marked closed

    # Partial today. A denial notification record requires appeal information and a
    # committee denial sets a 30-day appeal deadline. No decision clock (#1238), no
    # notice clock (#1242), and notices are not yet generated or sent (#481, #916).
    @F15 @F3 @F5 @partial
    Scenario: A late denial with no notice sent
      Given a referral received on 2026-07-05
      When the referral is denied on 2026-07-25
      Then the elapsed decision time of 20 days is recorded, and the denial counts as late against the decision clock
      And its notification timeliness stays recorded with the denial
      When no denial notice has been sent by 2026-08-05
      Then the denial is flagged "notice overdue" by 1 day
      And the notice template includes the right to appeal and the appeal deadline
