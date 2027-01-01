# Corvid data dictionary

This file is generated. Do not edit it by hand. Descriptions live in
`db/data_dictionary.yml`; after a migration, describe new columns there and run
`bundle exec rake data_dictionary:generate`. `bundle exec rake data_dictionary:check` (and the test
suite) fails when a column has no description or this file is stale.

Each column carries one marking, decided mechanically from its name and foreign keys
before the descriptions file is consulted:

- **token**: a reference into the host's vault, resolved through the adapter (ADR 0003).
- **identifier**: a Rails key, a foreign key, or an opaque external `*_identifier` (ADR 0001).
- **code**: a value from a closed set: a status enum or an external code system.
- **value**: anything else: amounts, counts, dates, flags and reference-data values.

## corvid_after_hours_intakes

One after-hours intake (a caller's structured voicemail); every PHI value the caller gives is held only as a vault token, and nothing is defaulted.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| callback_number_token | character varying | no |  | token | Vault token for the ten-digit callback number. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| date_of_birth_token | character varying | no |  | token | Vault token for the patient date of birth the caller gave. |
| emergency_nature_token | character varying | no |  | token | Vault token for the caller's description of the emergency. |
| facility_identifier | character varying | yes |  | identifier | Facility the intake belongs to, when set. |
| intake_identifier | character varying | no |  | identifier | Opaque identifier of the intake, also the case token its vault texts are stored under. |
| patient_name_token | character varying | no |  | token | Vault token for the patient name the caller gave. |
| received_at | timestamp(6) without time zone | no |  | value | When the voicemail was received, stored in UTC. |
| service_date | date | no |  | value | Date of the service the caller reported. |
| tenant_identifier | character varying | no |  | identifier | Tenant the intake belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| vendor_token | character varying | no |  | token | Vault token for the vendor the caller named. |

## corvid_alternate_resource_checks

One alternate-resource (payer of last resort) check per PRC referral and resource type, recording whether that resource covers the service.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| checked_at | timestamp(6) without time zone | yes |  | value | When eligibility was answered for this resource; null until verified. |
| coverage_end | date | yes |  | value | Coverage end date returned by the eligibility check. |
| coverage_start | date | yes |  | value | Coverage start date returned by the eligibility check. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| eligibility_group | character varying | yes |  | code | Medicaid eligibility group on a medicaid row (expansion_adult, waiver_adult, other, unknown); null otherwise. |
| eligibility_group_as_of | timestamp(6) without time zone | yes |  | value | When a stated source produced the eligibility group; null when unknown or the source is staff entry or inference. |
| eligibility_group_set_at | timestamp(6) without time zone | yes |  | value | When the eligibility group was recorded; present exactly when the group is. |
| eligibility_group_source | character varying | yes |  | code | Where the eligibility group came from (eligibility_response, state_case_data, registration, staff_entry, inferred); set together with the group. |
| group_number | character varying | yes |  | value | Insurance group number for the coverage, stored as entered; the engine does not write it. |
| payer_token | character varying | yes |  | token | Vault token for the payer name. |
| policy_token | character varying | yes |  | token | Vault token for the insurance policy number returned by the eligibility check. |
| prc_referral_id | bigint | no | corvid_prc_referrals.id | identifier | The PRC referral this check belongs to. |
| renewal_date | date | yes |  | value | Coverage renewal date returned by the eligibility check. |
| resource_type | character varying | no |  | code | Kind of alternate resource checked (Medicare part, Medicaid, VA, private insurance and so on). |
| response_data_token | character varying | yes |  | token | Vault token for the raw eligibility response. |
| status | character varying | no |  | code | Check outcome (not_checked, checking, enrolled, coordinated, not_enrolled, denied, exhausted, pending_enrollment). |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_api_call_logs

One usage row per CMS-0057-F API call, kept only for the annual public metrics (no request or response bodies).

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| api_name | character varying | no |  | code | Which CMS-0057-F API was called (pas, patient_access, provider_access, payer_to_payer). |
| app_identifier | character varying | yes |  | identifier | Opaque identifier of the calling application, counted for unique-app metrics. |
| called_at | timestamp(6) without time zone | no |  | value | When the call was made. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| endpoint | character varying | no |  | value | API endpoint path that was called, counted for calls-by-endpoint metrics. |
| facility_identifier | character varying | yes |  | identifier | Facility the call was made under, when known. |
| patient_identifier | character varying | yes |  | identifier | Opaque patient token the call concerned, counted for unique-patient metrics. |
| tenant_identifier | character varying | no |  | identifier | Tenant the call was made under. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_api_call_rollup_periods

One row per tenant-month that has been rolled up from corvid_api_call_logs; no row means not rolled up, never zero calls.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| complete | boolean | no |  | value | Whether the month plus the one-day settle period had passed at some roll-up; never cleared once set, and a row backdated into a complete month is counted only when the month is re-run. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| month | integer | no |  | value | Calendar month (1-12) of the rolled-up month. |
| rolled_up_at | timestamp(6) without time zone | no |  | value | Latest effective run time of a roll-up of the month; never moves backwards. |
| source_calls | bigint | no |  | value | Number of corvid_api_call_logs rows counted, equal to the month's summed rollup totals. |
| tenant_identifier | character varying | no |  | identifier | Tenant the rolled-up calls were made under. |
| time_zone | character varying | no |  | value | Time zone identifier the month was bounded in; every period of a tenant shares it, enforced by the rollup service under the tenant lock. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| year | integer | no |  | value | Calendar year of the rolled-up month. |

## corvid_api_call_rollups

Monthly count of CMS-0057-F API calls per tenant, api and endpoint, recounted from corvid_api_call_logs; counts only, no patient or app identifiers.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| api_name | character varying | no |  | code | Which CMS-0057-F API was called (pas, patient_access, provider_access, payer_to_payer). |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| endpoint | character varying | no |  | value | API endpoint path that was called. |
| month | integer | no |  | value | Calendar month (1-12) of the counted month. |
| tenant_identifier | character varying | no |  | identifier | Tenant the calls were made under. |
| total_calls | bigint | no |  | value | Number of calls in the month for this api and endpoint; set to the recount, never decreased. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| year | integer | no |  | value | Calendar year of the counted month. |

## corvid_asc_conversion_factors

CMS ASC conversion factor by calendar year and locality; reference data for ASC repricing (the wage index comes from corvid_ipps_hospital_rates).

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| calendar_year | integer | no |  | value | Calendar year the factor applies to. |
| conversion_factor | numeric(12,4) | no |  | value | ASC conversion factor in dollars per unit of payment weight. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| locality | character varying | no |  | code | CMS wage area or locality code; NATIONAL is the fallback row. |
| release_label | character varying | yes |  | value | Label of the CMS release the row was loaded from. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_asc_facilities

CMS Ambulatory Surgical Center registry rows, effective-dated, used to route a vendor's outpatient claims to ASC pricing.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| ccn | character varying | yes |  | code | CMS Certification Number of the facility; at least one of ccn or npi is present. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| effective_date | date | no |  | value | First date the ASC status applies. |
| end_date | date | yes |  | value | Last date the ASC status applies; null when open-ended. |
| facility_name | character varying | yes |  | value | Facility name as published in the CMS registry. |
| npi | character varying | yes |  | code | National Provider Identifier of the facility; at least one of ccn or npi is present. |
| source_release | character varying | yes |  | value | Label of the CMS source the row was loaded from. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_asc_hcpcs_rates

CMS ASC payment weight per HCPCS code by calendar year; reference data for ASC repricing.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| calendar_year | integer | no |  | value | Calendar year the weight applies to. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| hcpcs_code | character varying | no |  | code | HCPCS procedure code. |
| payment_indicator | character varying | yes |  | code | CMS ASC payment indicator for the code. |
| payment_weight | numeric(10,4) | no |  | value | ASC relative payment weight, multiplied by the conversion factor and wage index. |
| release_label | character varying | yes |  | value | Label of the CMS release the row was loaded from. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_billing_transactions

Audit log of clearinghouse and EDI interactions (eligibility, claims, claim status, remittance, payment); payloads are vault tokens.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| direction | character varying | no |  | code | Whether the transaction was inbound or outbound. |
| error_message | character varying | yes |  | value | Error text recorded when the transaction failed. |
| facility_identifier | character varying | yes |  | identifier | Facility the transaction belongs to, when known. |
| patient_identifier | character varying | yes |  | identifier | Opaque patient token the transaction concerns. |
| reference_identifier | character varying | yes |  | identifier | Opaque external reference for the transaction (for example a claim reference). |
| request_token | character varying | yes |  | token | Vault token for the request payload. |
| response_token | character varying | yes |  | token | Vault token for the response payload. |
| status | character varying | no |  | code | Transaction state (pending, completed, failed). |
| tenant_identifier | character varying | no |  | identifier | Tenant the transaction belongs to. |
| transaction_type | character varying | no |  | code | Kind of transaction (eligibility, claim, claim_status, remittance, payment). |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_cah_facilities

CMS Critical Access Hospital registry rows, effective-dated; a matching vendor is priced at 101 percent of the computed rate.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| ccn | character varying | yes |  | code | CMS Certification Number of the facility; at least one of ccn or npi is present. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| effective_date | date | no |  | value | First date the CAH status applies. |
| end_date | date | yes |  | value | Last date the CAH status applies; null when open-ended. |
| facility_name | character varying | yes |  | value | Facility name as published in the CMS registry. |
| npi | character varying | yes |  | code | National Provider Identifier of the facility; at least one of ccn or npi is present. |
| source_release | character varying | yes |  | value | Label of the CMS source the row was loaded from. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_care_team_members

Membership of a practitioner in an engine-owned care team.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| care_team_id | bigint | no | corvid_care_teams.id | identifier | The care team this member belongs to. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| end_date | date | yes |  | value | Last day of membership; null while the member is active. |
| lead | boolean | yes |  | value | Whether this member is the team lead; adding a new lead clears the flag on the others. |
| practitioner_identifier | character varying | no |  | identifier | Opaque practitioner token, resolved through the adapter. |
| role | character varying | yes |  | value | Member's role on the team, as supplied by the caller. |
| start_date | date | yes |  | value | First day of membership, when known. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_care_teams

An engine-owned care team within a tenant, optionally tied to a facility.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| description | text | yes |  | value | Optional text describing the team, written by the host app. |
| facility_identifier | character varying | yes |  | identifier | Facility the team belongs to, when set. |
| name | character varying | no |  | value | Label naming the team, required on save and exposed as the FHIR CareTeam name. |
| status | character varying | no |  | code | Team state (active, inactive). |
| tenant_identifier | character varying | no |  | identifier | Tenant the team belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_case_outcomes

Append-only life outcome recorded for a case in a program, codes only. An outcome is recorded, never inferred; no row means the outcome is unknown. Recording one never changes the case.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| case_id | bigint | no | corvid_cases.id | identifier | The case the outcome is about; the case must be enrolled in program_code. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| facility_identifier | character varying | yes |  | identifier | Facility the outcome belongs to, when set. |
| outcome_code | character varying | no |  | code | Life outcome from the program's outcome vocabulary in ProgramRegistry; a program without a vocabulary permits none. |
| outcome_on | date | no |  | value | Day the outcome happened; not before 2000-01-01 and not after the day it was recorded. |
| program_code | character varying | no |  | code | Program the outcome is recorded under; must be registered in ProgramRegistry. |
| recorded_by_identifier | character varying | no |  | identifier | Identifier of the staff member who recorded the outcome. |
| source | character varying | no |  | code | Where the outcome came from (staff_entry, outcome_event). |
| tenant_identifier | character varying | no |  | identifier | Tenant the outcome belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_case_programs

A case's enrollment in a program registered in ProgramRegistry; one row per case and program code.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| case_id | bigint | no | corvid_cases.id | identifier | The case that is enrolled. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| disenrollment_date | date | yes |  | value | Date enrollment ended; null while enrolled. |
| enrollment_date | date | no |  | value | Date enrollment began. |
| enrollment_status | character varying | no |  | code | Enrollment state (active, inactive, pending, terminated). |
| facility_identifier | character varying | yes |  | identifier | Facility the enrollment belongs to, when set. |
| program_code | character varying | no |  | code | Program code; must be registered in ProgramRegistry. |
| tenant_identifier | character varying | no |  | identifier | Tenant the enrollment belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_cases

The core Case record holding workflow state for one person's authorization lifecycle; patient details stay in the vault.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| care_setting | character varying | yes |  | code | Declared care setting (facility, community); null for a legacy case that declared none. Never inferred. |
| care_team_id | bigint | yes | corvid_care_teams.id | identifier | Engine-owned care team assigned to the case, if any. |
| closed_at | timestamp(6) without time zone | yes |  | value | When the case was closed. |
| community_identifier | character varying | yes |  | identifier | Opaque host-owned community the case sits in; set only for a community care setting. |
| conditions_token | character varying | yes |  | token | Vault token for the case's conditions blob. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| facility_identifier | character varying | yes |  | identifier | Facility the case belongs to, when set. |
| intake_at | timestamp(6) without time zone | yes |  | value | When intake happened. |
| lifecycle_status | character varying | no |  | code | Lifecycle stage (intake, active_followup, closure, closed). |
| notes_token | character varying | yes |  | token | Vault token for case notes. |
| patient_identifier | character varying | no |  | identifier | Opaque patient token, resolved through the adapter. |
| program_data_token | character varying | yes |  | token | Vault token for program-specific case data. |
| status | character varying | no |  | code | Case state (active, inactive, closed). |
| tenant_identifier | character varying | no |  | identifier | Tenant the case belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_claim_submissions

An 837 professional, institutional or dental claim tracked from draft through payer adjudication.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| adjustment_amount_cents | bigint | yes |  | value | Payer adjustment amount, in integer cents. |
| billed_amount_cents | bigint | yes |  | value | Billed amount in integer cents. |
| claim_identifier | character varying | yes |  | identifier | Identifier the clearinghouse adapter returned for the claim; unique. |
| claim_type | character varying | no |  | code | Claim form (professional, institutional, dental). |
| county_share_cents | bigint | yes |  | value | County share of the claim amount, in integer cents. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| currency_iso | character varying(3) | no |  | code | ISO 4217 currency of every amount on the row. |
| denial_reason_codes | character varying[] | no |  | code | Payer denial reason codes (CARC/RARC) recorded from status checks and remittance. |
| denial_reason_token | character varying | yes |  | token | Vault token for the payer's denial reason text. |
| denied_at | timestamp(6) without time zone | yes |  | value | When the claim was first denied. |
| diagnosis_codes_token | character varying | yes |  | token | Vault token for the claim's diagnosis codes. |
| facility_identifier | character varying | yes |  | identifier | Facility the claim belongs to, when set. |
| last_checked_at | timestamp(6) without time zone | yes |  | value | When claim status was last checked. |
| paid_amount_cents | bigint | yes |  | value | Amount the payer paid, in integer cents. |
| paid_date | date | yes |  | value | Date the payer paid. |
| patient_identifier | character varying | no |  | identifier | Opaque patient token the claim is for. |
| patient_responsibility_cents | bigint | yes |  | value | Patient responsibility amount, in integer cents. |
| payer_identifier | character varying | yes |  | identifier | Opaque payer token. |
| payer_name_token | character varying | yes |  | token | Vault token for the payer name. |
| prc_referral_id | bigint | yes | corvid_prc_referrals.id | identifier | The PRC referral this claim bills, when one matched. |
| procedure_codes_token | character varying | yes |  | token | Vault token for the claim's procedure codes. |
| provider_identifier | character varying | yes |  | identifier | Opaque billing provider token. |
| referral_identifier | character varying | yes |  | identifier | Opaque referral token the claim names, used to resolve prc_referral_id. |
| rejected_at | timestamp(6) without time zone | yes |  | value | When the claim was first rejected. |
| rejection_reason_token | character varying | yes |  | token | Vault token for the front-end rejection reason text. |
| service_date | date | yes |  | value | Date of service billed. |
| state_share_cents | bigint | yes |  | value | State share of the claim amount, in integer cents. |
| status | character varying | no |  | code | Claim state (draft, submitted, accepted, rejected, paid, denied, appealed, error). |
| submitted_at | timestamp(6) without time zone | yes |  | value | When the claim was submitted to the clearinghouse. |
| tenant_identifier | character varying | no |  | identifier | Tenant the claim belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_cms_fee_schedule_releases

Provenance of each ingested CMS fee schedule year, one row per year.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| cms_release_tag | character varying | no |  | value | CMS release tag of the ingested files. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| ingested_at | timestamp(6) without time zone | no |  | value | When the release was ingested. |
| parser_version | character varying | no |  | value | Version of the parser that ingested the release. |
| row_count | integer | no |  | value | Number of rows ingested. |
| source_checksum_sha256 | character varying | no |  | value | SHA-256 checksum of the source file. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| year | integer | no |  | value | Fee schedule year ingested; unique. |

## corvid_committee_reviews

A PRC committee review of a referral, with its decision and amounts; rationale and attendees are vault tokens.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| appeal_deadline | date | yes |  | value | Last date to appeal, set on denial when blank. |
| appeal_instructions_token | character varying | yes |  | token | Vault token for appeal instructions; required when denied. |
| approved_amount_cents | bigint | yes |  | value | Approved amount in integer cents; required when approved or modified. |
| attendees_token | character varying | yes |  | token | Vault token for the attendee list. |
| committee_date | date | yes |  | value | Date of the committee meeting. |
| conditions_token | character varying | yes |  | token | Vault token for conditions attached to the decision. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| currency_iso | character varying(3) | no |  | code | ISO 4217 currency of the amounts on the row. |
| decision | character varying | no |  | code | Committee decision (pending, approved, denied, deferred, modified). |
| documents_reviewed_token | character varying | yes |  | token | Vault token for the list of documents reviewed. |
| facility_identifier | character varying | yes |  | identifier | Facility the review belongs to, when set. |
| prc_referral_id | bigint | no | corvid_prc_referrals.id | identifier | The PRC referral under review. |
| rationale_token | character varying | yes |  | token | Vault token for the decision rationale; required when denied or deferred. |
| requested_amount_cents | bigint | yes |  | value | Requested amount in integer cents. |
| reviewer_identifier | character varying | yes |  | identifier | Opaque practitioner token of the reviewer. |
| tenant_identifier | character varying | no |  | identifier | Tenant the review belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_community_referral_transitions

Append-only history of a community referral's status changes, one row per transition whose from_status and to_status are the opening (null to initiated) or an allowed edge, with the actor and time.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| actor_identifier | character varying | no |  | identifier | Opaque identifier of the staff member who made the transition. |
| community_referral_id | bigint | no | corvid_community_referrals.id | identifier | The community referral that changed status. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| from_status | character varying | yes |  | code | Status before the transition; null exactly when sequence is 1. |
| occurred_at | timestamp(6) without time zone | no |  | value | When the transition happened. |
| reason_code | character varying | yes |  | code | Why a referral was declined or could not be reached, from that status's own list; null for every other transition. |
| sequence | integer | no |  | value | Position of the transition in the referral's history, starting at 1; unique per referral. |
| tenant_identifier | character varying | no |  | identifier | Tenant the transition belongs to. |
| to_status | character varying | no |  | code | Status after the transition (initiated, accepted, scheduled, delivered, outcome_recorded, declined, unable_to_reach). |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_community_referrals

A tenant-scoped referral to a community organisation, codes only; its status is meant to change only through an allowed transition recorded in corvid_community_referral_transitions (enforced by the model from corvid issue 1142; the database checks each history row on its own, not the chain).

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| facility_identifier | character varying | yes |  | identifier | Facility the referral belongs to, when set. |
| patient_identifier | character varying | no |  | identifier | Opaque patient token the referral is for. |
| receiving_organization_identifier | character varying | no |  | identifier | Opaque identifier of the community organisation the referral is sent to. |
| referral_identifier | character varying | no |  | identifier | Referral identifier, unique within the tenant. |
| status | character varying | no |  | code | Current lifecycle status (initiated, accepted, scheduled, delivered, outcome_recorded, declined, unable_to_reach); the history in corvid_community_referral_transitions is the record of how it got there. |
| tenant_identifier | character varying | no |  | identifier | Tenant the referral belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_compensation_plan_components

One pay rule on a compensation plan. Kind selects which value fields are required; every other value field is null. Amounts are integer cents. A component may be inserted only in the plan's create transaction. A component cannot be deleted while its plan row still exists; destroying a not-yet-effective plan cascades to its components.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| amount_cents | bigint | yes |  | value | Amount in integer cents. Required for base_salary, per_encounter, per_shift and fixed_adjustment; null on other kinds. fixed_adjustment must be nonzero and may be negative. |
| collections_fraction | numeric(7,6) | yes |  | value | Collections share as a fraction greater than 0 and at most 1, at most six decimal places; required for collections_percentage and null otherwise. |
| compensation_plan_id | bigint | no |  | identifier | The compensation plan this component belongs to. The composite foreign key requires the same tenant and currency as the plan and cascades when the plan is deleted. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| currency_iso | character varying(3) | no |  | code | ISO 4217 currency of amount_cents as three uppercase letters; copied from the plan when unset and must match the plan. |
| kind | character varying | no |  | code | Pay-rule kind (base_salary, wrvu_rate, collections_percentage, per_encounter, per_shift, fixed_adjustment). |
| period | character varying | yes |  | code | Pay period for base_salary (weekly, biweekly, semimonthly, monthly, annual); null on other kinds. |
| rate_per_wrvu | numeric(12,4) | yes |  | value | Rate per work RVU in currency major units, at most four decimal places; required for wrvu_rate and null otherwise. |
| tenant_identifier | character varying | no |  | identifier | Tenant the component belongs to; must be non-blank and must match the plan. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| wrvu_threshold | numeric(12,2) | yes |  | value | Work RVU threshold, at most two decimal places; required for wrvu_rate and null otherwise. There is no default. |

## corvid_compensation_plans

A versioned provider compensation plan for one tenant. Rows are append-only. A plan cannot commit without at least one component. A plan whose effective_on has begun anywhere on earth cannot be deleted. in_force selects the latest plan effective on a date.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time, set by the database to the UTC transaction timestamp. |
| currency_iso | character varying(3) | no |  | code | ISO 4217 currency of the plan's amounts as three uppercase letters. |
| effective_on | date | no |  | value | First calendar day the plan is in force. |
| provider_token | character varying | no |  | token | Opaque provider token the plan applies to, matching the provider token pattern. |
| tenant_identifier | character varying | no |  | identifier | Tenant the plan belongs to; must be non-blank. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| version | integer | no |  | value | Positive integer version of the plan from 1 through 2147483647; unique per tenant and provider token. |

## corvid_determinations

A recorded decision about a polymorphic record (a case or a referral), with method and outcome.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| decision_method | character varying | no |  | code | How the decision was made (automated, staff_review, committee_review). |
| determinable_id | bigint | no |  | identifier | Id of the record the determination is about. |
| determinable_type | character varying | no |  | value | Class name of the record the determination is about. |
| determination_data_token | character varying | yes |  | token | Vault token for supporting determination data. |
| determined_at | timestamp(6) without time zone | yes |  | value | When the decision was made; defaults to creation time. |
| determined_by_identifier | character varying | yes |  | identifier | Opaque practitioner token of who decided; required unless automated. |
| facility_identifier | character varying | yes |  | identifier | Facility the determination belongs to, when set. |
| outcome | character varying | no |  | code | Decision outcome (approved, denied, deferred, pending_review). |
| reasons_token | character varying | yes |  | token | Vault token for the decision reasons; required when denied. |
| tenant_identifier | character varying | no |  | identifier | Tenant the determination belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_eligibility_checklists

The seven PRC eligibility documentation items for one referral, each with when it was completed and its source or approver.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| application_complete | boolean | no |  | value | Whether the application is complete. |
| application_completed_at | timestamp(6) without time zone | yes |  | value | When the application was marked complete. |
| application_completed_by_identifier | character varying | yes |  | identifier | Opaque token of who marked the application complete. |
| clinical_necessity_documentation_source | character varying | yes |  | value | Source of the clinical necessity documentation, as supplied by the caller. |
| clinical_necessity_documented | boolean | no |  | value | Whether clinical necessity is documented. |
| clinical_necessity_documented_at | timestamp(6) without time zone | yes |  | value | When clinical necessity was documented. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| enrollment_verification_source | character varying | yes |  | value | Source the enrollment verification relied on, as supplied by the caller. |
| enrollment_verified | boolean | no |  | value | Whether tribal enrollment was verified. |
| enrollment_verified_at | timestamp(6) without time zone | yes |  | value | When enrollment was verified. |
| facility_identifier | character varying | yes |  | identifier | Facility the checklist belongs to, when set. |
| identity_verification_source | character varying | yes |  | value | Source the identity verification relied on, as supplied by the caller. |
| identity_verified | boolean | no |  | value | Whether identity was verified. |
| identity_verified_at | timestamp(6) without time zone | yes |  | value | When identity was verified. |
| insurance_verification_source | character varying | yes |  | value | Source the insurance verification relied on, as supplied by the caller. |
| insurance_verified | boolean | no |  | value | Whether insurance was verified. |
| insurance_verified_at | timestamp(6) without time zone | yes |  | value | When insurance was verified. |
| management_approved | boolean | no |  | value | Whether management approved; cleared when another item is withdrawn. |
| management_approved_at | timestamp(6) without time zone | yes |  | value | When management approved. |
| management_approved_by_identifier | character varying | yes |  | identifier | Opaque token of the approving manager. |
| prc_referral_id | bigint | no | corvid_prc_referrals.id | identifier | The PRC referral the checklist documents; one checklist per referral. |
| residency_verification_source | character varying | yes |  | value | Source the residency verification relied on, as supplied by the caller. |
| residency_verified | boolean | no |  | value | Whether residency was verified. |
| residency_verified_at | timestamp(6) without time zone | yes |  | value | When residency was verified. |
| tenant_identifier | character varying | no |  | identifier | Tenant the checklist belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_facility_authorities

The effective-dated billing authority a facility holds (IHS direct, 638 contract or compact, UIO, FQHC), used by FMAP classification.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| air_eligible | boolean | no |  | value | Whether the facility may bill the all-inclusive rate. |
| authority_type | character varying | no |  | code | Authority the facility bills under (ihs_direct, contract_638, compact_638, uio, fqhc, other). |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| effective_on | date | no |  | value | First date the authority is held; required. |
| expires_on | date | yes |  | value | Last date the authority is held; null when open-ended. |
| facility_identifier | character varying | no |  | identifier | Facility that holds the authority. |
| four_walls_exception_basis | character varying | yes |  | value | Basis on which the facility may claim the all-inclusive rate outside its four walls. |
| service_area | character varying | yes |  | value | Service area the authority covers. |
| tenant_identifier | character varying | no |  | identifier | Tenant the authority belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_fee_schedule_entries

Medicare Physician Fee Schedule entry per CPT code, locality and effective date; public CMS reference data.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| conversion_factor | numeric(8,4) | yes |  | value | PFS conversion factor in dollars per RVU. |
| cpt_code | character varying | no |  | code | CPT/HCPCS procedure code. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| description | character varying | yes |  | value | CMS short description of the procedure code. |
| effective_date | date | no |  | value | First date the rate applies. |
| locality | character varying | no |  | code | CMS Physician Fee Schedule locality code. |
| mp_gpci | numeric(8,4) | yes |  | value | Malpractice geographic practice cost index for the locality. |
| mp_rvu | numeric(8,4) | yes |  | value | Malpractice relative value units. |
| pe_gpci | numeric(8,4) | yes |  | value | Practice expense geographic practice cost index for the locality. |
| pe_rvu | numeric(8,4) | yes |  | value | Practice expense relative value units. |
| release_label | character varying | yes |  | value | Label of the CMS release the row was loaded from. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| work_gpci | numeric(8,4) | yes |  | value | Work geographic practice cost index for the locality. |
| work_rvu | numeric(8,4) | yes |  | value | Work relative value units. |

## corvid_fee_schedules

A tenant's sliding-fee schedule for a program; discount tiers by poverty level are held in the vault.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| active | boolean | yes |  | value | Whether the schedule is active. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| effective_date | date | yes |  | value | First date the schedule applies; required on save. |
| end_date | date | yes |  | value | Last date the schedule applies; must be after effective_date. |
| facility_identifier | character varying | yes |  | identifier | Facility the schedule applies to, when set. |
| name | character varying | no |  | value | Label naming the schedule; required on save. |
| program | character varying | yes |  | value | Program the schedule applies to; required on save. |
| tenant_identifier | character varying | no |  | identifier | Tenant the schedule belongs to. |
| tiers_token | character varying | yes |  | token | Vault token for the discount tiers. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_fmap_determinations

One FMAP classification of an encounter, with the rule applied, the evidence chain and the best-available category; corrections append a superseding row.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| aian_verified | boolean | no |  | value | Whether AI/AN status was verified for the classification. |
| authority_type | character varying | yes |  | code | Authority type of that facility authority at classification time. |
| best_available_category | character varying | yes |  | code | Category the encounter could reach with full evidence. |
| best_available_rule_key | character varying | yes | corvid_fmap_rules.rule_key | identifier | Rule behind the best-available category. |
| category | character varying | no |  | code | FMAP category determined, or undetermined when no rule applied. |
| claim_reference | character varying | yes |  | value | Reference of the claim built from this determination; once set the row is immutable. |
| coverage_group | character varying | yes |  | code | Medicaid coverage group the classification used (expansion_adult, waiver_adult, other, unknown). |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| date_of_service | date | no |  | value | Encounter date of service; rules in force on it are applied. |
| determination_reason | character varying | yes |  | code | Why the row is undetermined or below the suggested tier (no_rules_in_force, no_matching_rule, unevidenced_100_percent). |
| determined_at | timestamp(6) without time zone | no |  | value | When the classification was made. |
| encounter_identifier | character varying | no |  | identifier | Opaque encounter token. |
| evidence_refs | jsonb | no |  | value | JSON array of evidence entries (what each supports and a vault reference). |
| facility_authority_id | bigint | yes | corvid_facility_authorities.id | identifier | Facility authority the classification was decided on. |
| facility_identifier | character varying | yes |  | identifier | Facility of the encounter, when known. |
| fmap_percent | numeric(5,2) | yes |  | value | Federal match percent applied; null when undetermined. |
| jurisdiction | character varying | no |  | code | Two-letter state or territory code. |
| missing_evidence | jsonb | no |  | code | JSON array of evidence terms missing to reach the best-available category. |
| person_identifier | character varying | yes |  | identifier | Opaque person token, when known. |
| received_through_basis | character varying | yes |  | code | Basis for received-through status (facility_authority, cca). |
| rule_citations | jsonb | no |  | value | JSON array of statutory citations of the applied rule. |
| rule_key | character varying | yes | corvid_fmap_rules.rule_key | identifier | Rule applied; null when undetermined. |
| state_share_delta_cents | bigint | yes |  | value | State share difference between the determined and best-available category, in integer cents. |
| superseded_by_id | bigint | yes | corvid_fmap_determinations.id | identifier | The determination that corrects this one, if any. |
| tenant_identifier | character varying | no |  | identifier | Tenant the determination belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_fmap_rules

Statutory FMAP rules as global reference data, effective-dated so a date of service is classified under the rules then in force.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| category | character varying | no |  | code | FMAP category the rule grants. |
| coverage_group | character varying | yes |  | code | Medicaid coverage group the rule is limited to; null for any. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| effective_on | date | yes |  | value | First date the rule is in force; null means dormant. |
| expires_on | date | yes |  | value | Last date the rule is in force; null when open-ended. |
| facility_authority_types | jsonb | no |  | value | JSON array of authority types the rule applies to; empty means any. |
| fmap_percent | numeric(5,2) | yes |  | value | Federal match percent the rule grants. |
| jurisdiction | character varying | no |  | code | US or a two-letter state code the rule applies in. |
| notes | text | yes |  | value | Plain-language explanation of the rule, loaded from the shipped rule file. |
| received_through_bases | jsonb | no |  | value | JSON array of received-through bases the rule accepts; empty means any. |
| requires_aian | boolean | no |  | value | Whether the rule requires verified AI/AN status. |
| requires_received_through | boolean | no |  | value | Whether the rule requires a received-through basis. |
| rule_key | character varying | no |  | value | Stable unique key of the rule, referenced by determinations. |
| statutory_citation | character varying | no |  | value | Statutory citation the rule rests on. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_ipps_drg_weights

CMS IPPS DRG relative weight by federal fiscal year; reference data for inpatient repricing.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| drg_code | character varying | no |  | code | MS-DRG code. |
| fiscal_year | integer | no |  | value | Federal fiscal year the weight applies to. |
| relative_weight | numeric(8,4) | no |  | value | DRG relative weight. |
| release_label | character varying | yes |  | value | Label of the CMS release the row was loaded from. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_ipps_hospital_rates

CMS IPPS hospital base rate and wage index by federal fiscal year and locality.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| base_rate | numeric(12,2) | no |  | value | IPPS base rate in dollars. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| fiscal_year | integer | no |  | value | Federal fiscal year the rate applies to. |
| locality | character varying | no |  | code | CMS wage area or locality code; NATIONAL is the fallback row. |
| release_label | character varying | yes |  | value | Label of the CMS release the row was loaded from. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| wage_index | numeric(8,4) | no |  | value | Wage index applied with the base rate. |

## corvid_isdeaa_cost_entries

Append-only CSC and 105(l) lease cost rows in integer cents. A null amount means the figure is unknown. A correction must name an entry of the same tenant and cost type. Rows are tracked and reported only.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| amount_cents | bigint | yes |  | value | Cost amount in integer cents; null when the amount is unknown. |
| corrects_entry_id | bigint | yes |  | identifier | The earlier entry this row corrects, when it is a correction. The database requires the same tenant and cost type; null skips that check. Each entry is corrected at most once. |
| cost_type | character varying | no |  | code | Which cost is recorded (csc, lease_105l). |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| facility_identifier | character varying | yes |  | identifier | Facility the cost applies to. Required for a lease_105l row; optional for csc. |
| period_end | date | no |  | value | Last day of the cost period, on or after period_start. |
| period_start | date | no |  | value | First day of the cost period. |
| program_identifier | character varying | yes |  | identifier | Program the cost applies to. Required for a csc row; optional for lease_105l. |
| recorded_by_identifier | character varying | no |  | identifier | Opaque identifier of the staff member who recorded the row. |
| source_note | character varying | no |  | value | Short citation of where the figure came from. Omitted from period summaries. |
| tenant_identifier | character varying | no |  | identifier | Tenant the entry belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_medicaid_renewals

Append-only Medicaid renewal or redetermination date per member. A null renewal_due_on means the date is unknown, never that the member is not due.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| as_of_on | date | no |  | value | Day this fact was known. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| facility_identifier | character varying | yes |  | identifier | Facility the renewal belongs to. Null when the member is not assigned to a facility. |
| patient_identifier | character varying | no |  | identifier | Opaque identifier of the member the renewal is about. |
| renewal_due_on | date | yes |  | value | Date the Medicaid renewal is due. Null means the date is unknown, not that the member is not due. |
| source | character varying | no |  | code | Where the date came from (eligibility_response, state_case_data, staff_entry). |
| tenant_identifier | character varying | no |  | identifier | Tenant the renewal belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_network_providers

Practitioners a tenant may refer to. specialty_code and accepts_ihs_chs are null when unknown, and null is never a match.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| accepts_ihs_chs | boolean | yes |  | value | Whether the practitioner accepts IHS/CHS. Null means unknown and is never a match; the column has no default. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| practitioner_identifier | character varying | no |  | identifier | Opaque adapter token for the practitioner. |
| specialty_code | character varying | yes |  | code | Specialty code when known; null means unknown and is never a match. |
| tenant_identifier | character varying | no |  | identifier | Tenant the provider belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_npi_ccn_crosswalks

NPI to CCN mapping by time window, used to match an NPI-keyed vendor against the CCN-keyed CAH and ASC registries.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| ccn | character varying | no |  | code | CMS Certification Number the NPI billed under. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| effective_date | date | yes |  | value | First date of the mapping; null when unknown. |
| end_date | date | yes |  | value | Last date of the mapping; null when open-ended. |
| npi | character varying | no |  | code | National Provider Identifier. |
| source_release | character varying | yes |  | value | Label of the source snapshot; the latest snapshot wins. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_opps_apc_weights

CMS OPPS APC relative weight by calendar year; reference data for hospital outpatient repricing.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| apc_code | character varying | no |  | code | OPPS Ambulatory Payment Classification code. |
| calendar_year | integer | no |  | value | Calendar year the weight applies to. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| relative_weight | numeric(8,4) | no |  | value | APC relative weight. |
| release_label | character varying | yes |  | value | Label of the CMS release the row was loaded from. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_opps_conversion_factors

CMS OPPS conversion factor by calendar year and locality (the wage index comes from corvid_ipps_hospital_rates).

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| calendar_year | integer | no |  | value | Calendar year the factor applies to. |
| conversion_factor | numeric(12,4) | no |  | value | OPPS conversion factor in dollars per unit of relative weight. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| locality | character varying | no |  | code | CMS wage area or locality code; NATIONAL is the fallback row. |
| release_label | character varying | yes |  | value | Label of the CMS release the row was loaded from. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_patient_notifications

Channel-agnostic patient notification emitted when a PRC referral is submitted, approved, denied, or needs documents; fixed template text and tokens only, no clinical or patient-identifying text. Delivery is a later slice.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| appeal_info | text | yes |  | value | Fixed template text on how to ask for a denial to be reviewed; required on a referral_denied row and blank on other kinds (database check). States no deadline or citation. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| document_types | character varying[] | yes |  | code | Codes of the documents requested (proof_of_residency, proof_of_tribal_affiliation, alternate_resource_determination, insurance_card, income_verification); at least one on a documentation_needed row and empty on other kinds (database check). The database refuses an unknown code or a NULL element. |
| documentation_request_identifier | character varying | yes |  | identifier | Opaque identifier of the documentation request; required on a documentation_needed row and blank on other kinds (database check). |
| explanation_token | character varying | yes |  | token | Vault token of the latest denied determination's reasons; required on a referral_denied row and blank on other kinds (database check). Never free text. |
| facility_identifier | character varying | yes |  | identifier | Facility copied from the referral, when set. |
| idempotency_key | character varying | no |  | value | Deterministic key prc_referral:<id>:patient_notification:<kind>, with :<request_identifier> appended for documentation_needed. The unique index is the only guard. |
| kind | character varying | no |  | code | Notification trigger (referral_submitted, referral_approved, referral_denied, documentation_needed). |
| next_steps | text | no |  | value | Fixed template text telling the patient what happens next; no referral or patient data is interpolated. |
| prc_referral_id | bigint | no | corvid_prc_referrals.id | identifier | The PRC referral this notification is about; the patient is reached through it. |
| referral_status | character varying | no |  | code | Referral status that triggered the notification, as persisted when it was emitted. |
| tenant_identifier | character varying | no |  | identifier | Tenant the notification belongs to, copied from the referral. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_payments

A patient payment (copay, balance, patient responsibility) processed through the payment adapter.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| amount_cents | bigint | no |  | value | Payment amount in integer cents; must be positive. |
| claim_submission_identifier | character varying | yes |  | identifier | Opaque reference to the claim the payment relates to. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| currency_iso | character varying(3) | no |  | code | ISO 4217 currency of the amount. |
| description | character varying | yes |  | value | Payment description passed to the payment adapter. |
| facility_identifier | character varying | yes |  | identifier | Facility the payment belongs to, when set. |
| patient_identifier | character varying | no |  | identifier | Opaque patient token the payment is for. |
| payment_identifier | character varying | yes |  | identifier | Identifier the payment adapter returned; unique. |
| receipt_url | character varying | yes |  | value | Receipt URL returned by the payment processor on success. |
| status | character varying | no |  | code | Payment state (pending, processing, succeeded, failed, refunded). |
| tenant_identifier | character varying | no |  | identifier | Tenant the payment belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_prc_eligibility_decisions

Audit record of one tribal PRC eligibility decision, written atomically with the decision.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| as_of_date | date | no |  | value | Date eligibility was decided as of. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| decided_at | timestamp(6) without time zone | no |  | value | When the decision was made. |
| decided_by_identifier | character varying | yes |  | identifier | Opaque token of who requested the decision, when known. |
| eligible | boolean | no |  | value | Whether the person was found eligible. |
| facility_identifier | character varying | no |  | identifier | Facility the decision was made for. |
| person_identifier | character varying | no |  | identifier | Opaque person token the decision is about. |
| provider_confidence | character varying | yes |  | code | Confidence of the enrollment answer (verified, stale, unavailable). |
| provider_source | character varying | yes |  | value | Class name of the adapter that answered. |
| reason_codes | jsonb | no |  | code | JSON array of stable reason codes from TribalEligibilityService. |
| tenant_identifier | character varying | no |  | identifier | Tenant the decision belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| verification_snapshot_hash | character varying | yes |  | value | HMAC-SHA256 of the adapter responses (ADR 0008); write-once. |
| verification_snapshot_key_version | character varying | yes |  | value | Version of the key used for the snapshot hash; write-once. |

## corvid_prc_obligations

One PRC obligation imported from an RPMS PRC export file (the O-record) with source-file provenance.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| balance_cents | bigint | yes |  | value | Balance amount in integer cents. |
| billed_amount_cents | bigint | yes |  | value | Billed amount in integer cents. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| currency_iso | character varying(3) | no |  | code | ISO 4217 currency of the amounts on the row. |
| facility_identifier | character varying | no |  | identifier | Facility code from the export. |
| fiscal_year | integer | yes |  | value | Fiscal year of the obligation. |
| imported_at | timestamp(6) without time zone | no |  | value | When the row was imported. |
| obligation_id | character varying | no |  | identifier | Obligation number from the export; unique per tenant. |
| paid_amount_cents | bigint | yes |  | value | Paid amount in integer cents. |
| patient_dfn | character varying | yes |  | value | RPMS patient record number (DFN) copied from the export; a raw host patient number, not a vault token. |
| procedure_code | character varying | yes |  | code | Procedure code from the export, mapped through PrcProcedureDictionary. |
| savings_cents | bigint | yes |  | value | Savings amount in integer cents. |
| service_date | date | yes |  | value | Date of service. |
| source_file | character varying | yes |  | value | Name of the export file the row was imported from. |
| status | character varying | yes |  | value | Obligation status from the export. |
| tenant_identifier | character varying | no |  | identifier | Tenant the obligation belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| vendor_id | character varying | yes |  | identifier | Vendor key from the export (a CCN or an NPI, depending on the source). |

## corvid_prc_overpayment_analyses

One overpayment analysis pass over a PRC obligation; rows accumulate so earlier estimates stay visible.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| analyzed_at | timestamp(6) without time zone | no |  | value | When the analysis ran. |
| analyzer_version | character varying | no |  | value | Version of PrcOverpaymentAnalyzer that wrote the row. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| currency_iso | character varying(3) | no |  | code | ISO 4217 currency of the amounts on the row. |
| medicare_equivalent_cents | bigint | yes |  | value | Medicare-equivalent amount in integer cents. |
| notes | text | yes |  | value | Explanation of how the obligation was priced or why it could not be. |
| overpayment_cents | bigint | yes |  | value | Paid amount above the Medicare equivalent, in integer cents. |
| payment_system | character varying | yes |  | code | Medicare payment system used to price (pfs, ipps, asc, opps); null when unmapped. |
| prc_obligation_id | bigint | no | corvid_prc_obligations.id | identifier | The obligation analysed. |
| rate_source | character varying | yes |  | value | Whether the rate came from real CMS data or a stub estimate. |
| rate_source_release | character varying | yes |  | value | CMS release label of the rate used, when any. |
| recovery_confidence | character varying | no |  | code | Confidence in the recovery estimate (clear, stub_estimate, no_rate_for_year, unmapped_procedure, unmapped_facility, missing_service_date). |
| tenant_identifier | character varying | no |  | identifier | Tenant the analysis belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_prc_payments

One payment from a PRC export's P-record; an obligation may have several.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| amount_cents | bigint | yes |  | value | Payment amount in integer cents. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| currency_iso | character varying(3) | no |  | code | ISO 4217 currency of the amount. |
| paid_date | date | yes |  | value | Date paid. |
| payment_id | character varying | no |  | identifier | Payment number from the export; unique per tenant. |
| prc_obligation_id | bigint | no | corvid_prc_obligations.id | identifier | The obligation paid. |
| tenant_identifier | character varying | no |  | identifier | Tenant the payment belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| vendor_name | character varying | yes |  | value | Vendor name from the export. |

## corvid_prc_referrals

The PRC authorization workflow for a service request that lives in the EHR; reasons and rationales are vault tokens.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| authorization_number | character varying | yes |  | value | Authorization number cached from the EHR. |
| authorization_number_cached_at | timestamp(6) without time zone | yes |  | value | When authorization_number was last refreshed from the EHR. |
| case_id | bigint | no | corvid_cases.id | identifier | The case the referral belongs to. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| currency_iso | character varying(3) | no |  | code | ISO 4217 currency of the estimated cost. |
| current_activity | character varying | yes |  | value | Short label of the current workflow activity. |
| decided_at | timestamp(6) without time zone | yes |  | value | When the referral was authorized, denied, or deferred; null means the decision time is not recorded. |
| deferred_reason_token | character varying | yes |  | token | Vault token for the deferral reason. |
| emergency_flag | boolean | yes |  | value | Whether this is an emergency referral subject to the notification window. |
| estimated_cost_cents | bigint | yes |  | value | Estimated cost in integer cents. |
| exception_approved | boolean | yes |  | value | Outcome of the late-notification exception review; null until reviewed. |
| exception_rationale_token | character varying | yes |  | token | Vault token for the exception review rationale. |
| exception_reviewed_at | timestamp(6) without time zone | yes |  | value | When the exception was reviewed. |
| exception_reviewed_by_identifier | character varying | yes |  | identifier | Opaque token of the exception reviewer. |
| facility_identifier | character varying | yes |  | identifier | Facility the referral belongs to, when set. |
| flagged_for_review | boolean | yes |  | value | Whether the referral needs committee review. |
| late_notification_documented_at | timestamp(6) without time zone | yes |  | value | When the late notification was documented. |
| late_notification_documented_by_identifier | character varying | yes |  | identifier | Opaque token of who documented the late notification. |
| late_notification_reason_token | character varying | yes |  | token | Vault token for the late-notification reason. |
| management_rejected_at | timestamp(6) without time zone | yes |  | value | When management rejected the referral. |
| management_rejected_by_identifier | character varying | yes |  | identifier | Opaque token of the rejecting manager. |
| management_rejection_reason_token | character varying | yes |  | token | Vault token for the management rejection reason. |
| medical_priority | integer | yes |  | value | Medical priority level cached from the EHR. |
| medical_priority_cached_at | timestamp(6) without time zone | yes |  | value | When medical_priority was last refreshed from the EHR. |
| notification_date | timestamp(6) without time zone | yes |  | value | When the emergency notification was received. |
| priority_system | character varying | yes |  | code | Priority scheme used (corvid_v1); null until a priority is assigned. |
| referral_identifier | character varying | no |  | identifier | Opaque referral token, resolved through the adapter; unique per tenant and facility. |
| status | character varying | no |  | code | Workflow state (draft through authorized, denied, deferred or cancelled). |
| submitted_at | timestamp(6) without time zone | yes |  | value | When the referral was submitted; null means the submit time is not recorded. |
| submitted_by_identifier | character varying | yes |  | identifier | Opaque token of who submitted the referral. |
| tenant_identifier | character varying | no |  | identifier | Tenant the referral belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_provider_credentials

Append-only credentialing fact for a provider with a payer. A null npi_verified_on means the NPI is not verified, never that it was.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| as_of_on | date | no |  | value | Day this fact was known. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| effective_on | date | no |  | value | First day the enrollment covers. |
| enrollment_status | character varying | no |  | code | Enrollment status with the payer (enrolled, pending, denied, terminated). |
| expires_on | date | no |  | value | Last day the enrollment covers. |
| npi | character varying | no |  | code | National Provider Identifier of the provider, ten digits. |
| npi_verified_on | date | yes |  | value | Day the NPI was verified. Null means not verified; it is never read as verified. |
| payer_identifier | character varying | no |  | identifier | Opaque identifier of the payer the provider is enrolled with. |
| provider_identifier | character varying | no |  | identifier | Opaque identifier of the provider. |
| tenant_identifier | character varying | no |  | identifier | Tenant the credential belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_referral_contact_attempts

Append-only attempts to reach a client about a PRC referral, codes only; a correction is a new row naming the attempt it corrects.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| appointment_on | date | yes |  | value | Appointment date arranged during the attempt, when one was. |
| attempted_at | timestamp(6) without time zone | no |  | value | When the attempt was made, stored in UTC. |
| channel | character varying | no |  | code | How contact was attempted (phone, text, mail, in_person, outreach_app, portal). |
| confirmed_by_identifier | character varying | no |  | identifier | Opaque identifier of the staff member who confirmed the attempt. |
| corrects_attempt_id | bigint | yes | corvid_referral_contact_attempts.id | identifier | The earlier attempt this row corrects, when it is a correction; each attempt is corrected at most once. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| facility_identifier | character varying | yes |  | identifier | Facility the attempt belongs to, when set. |
| outcome | character varying | no |  | code | What happened (reached, reached_declined, not_reached, wrong_number). |
| prc_referral_id | bigint | no | corvid_prc_referrals.id | identifier | The PRC referral the attempt is about. |
| tenant_identifier | character varying | no |  | identifier | Tenant the attempt belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_referral_follow_up_requests

Append-only follow-up requests from a treating provider against a PRC referral, entered by staff; the code lists are vaulted and only their tokens are kept.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| diagnosis_codes_token | character varying | no |  | token | Vault token for the ICD-10-CM diagnosis codes supporting the request. |
| entered_by_identifier | character varying | no |  | identifier | Opaque identifier of the staff member who entered the request. |
| facility_identifier | character varying | no |  | identifier | Facility the request belongs to, copied from the referral. |
| prc_referral_id | bigint | no | corvid_prc_referrals.id | identifier | The PRC referral the request is made against. |
| requesting_provider_identifier | character varying | no |  | identifier | Opaque identifier of the treating provider making the request. |
| service_codes_token | character varying | no |  | token | Vault token for the recommended CPT or HCPCS service codes. |
| source | character varying | no |  | code | How the request arrived (staff_entry). |
| submitted_at | timestamp(6) without time zone | no |  | value | When the provider submitted the request. |
| tenant_identifier | character varying | no |  | identifier | Tenant the request belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| urgency | character varying | no |  | code | Requested urgency (routine, urgent, asap, stat). |

## corvid_referral_follow_ups

Append-only staff follow-ups on a PRC referral, codes only; recording one never changes the referral's status or fulfilment.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| appointment_on | date | yes |  | value | Appointment date arranged during the follow-up, when one was. |
| barrier_codes | character varying[] | no |  | code | Barrier codes recorded on the follow-up (transport, cost, unaware, other); empty when none were named. The database refuses an unknown code or a NULL element. |
| barrier_note_token | character varying | yes |  | token | Vault token for a barrier note, when one was recorded. |
| channel | character varying | no |  | code | How contact was made (staff_call, outreach_app, portal). |
| confirmed_by_identifier | character varying | no |  | identifier | Opaque identifier of the staff member who confirmed the follow-up. |
| contacted_on | date | no |  | value | Day the follow-up contact was made. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| facility_identifier | character varying | yes |  | identifier | Facility the follow-up belongs to, when set; must match the referral's facility. |
| outcome | character varying | no |  | code | What happened (reached, not_reached, declined). |
| prc_referral_id | bigint | no | corvid_prc_referrals.id | identifier | The PRC referral the follow-up is about. |
| tenant_identifier | character varying | no |  | identifier | Tenant the follow-up belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_referral_fulfilment_reports

Append-only external reports of whether a PRC referral's care was delivered; the latest report wins.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| detail_token | character varying | yes |  | token | Vault token for the reported circumstance text. |
| facility_identifier | character varying | yes |  | identifier | Facility the report belongs to, when set. |
| outcome | character varying | no |  | code | Reported outcome (delivered, not_delivered). |
| prc_referral_id | bigint | no | corvid_prc_referrals.id | identifier | The PRC referral reported on. |
| reported_at | timestamp(6) without time zone | no |  | value | When the report was made. |
| source | character varying | no |  | code | Who reported (receiving_specialist, patient, staff, other). |
| tenant_identifier | character varying | no |  | identifier | Tenant the report belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_referral_status_syncs

Durable outbox of EHR referral-status syncs; one row per referral and terminal status, written when the transition commits and sent by a job.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| attempts | integer | no |  | value | Remote calls made for this row. This count is the job's retry budget. |
| chs_approval_status | character varying | no |  | code | CHS approval code sent to the EHR (A, D, or P). |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| dead_lettered_at | timestamp(6) without time zone | yes |  | value | When the row stopped retrying. |
| facility_identifier | character varying | yes |  | identifier | Facility copied from the referral, when set. |
| idempotency_key | character varying | no |  | value | Deterministic key prc_referral:<id>:chs_status:<target_status>. The unique index is the only guard. |
| last_error_class | character varying | yes |  | value | Ruby class name of the last failed attempt. Exception messages are not stored. |
| prc_referral_id | bigint | no | corvid_prc_referrals.id | identifier | The PRC referral this sync belongs to. |
| referral_identifier | character varying | no |  | identifier | Opaque EHR referral token the job updates. |
| state | character varying | no |  | code | Outbox state (pending, synced, superseded, dead_lettered). |
| synced_at | timestamp(6) without time zone | yes |  | value | When the adapter returned exactly true. |
| target_status | character varying | no |  | code | Referral status to publish (authorized, denied, deferred). |
| tenant_identifier | character varying | no |  | identifier | Tenant the sync belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_resources

Tenant-scoped inventory of resources handed out in units (housing units, treatment beds, in-home support slots), with capacity and how many units are taken; 0 <= occupied <= capacity is enforced by check constraints.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| capacity | integer | no |  | value | Number of units the resource has; never negative. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| facility_identifier | character varying | yes |  | identifier | Facility the resource belongs to, when set. |
| occupied | integer | no |  | value | Number of units currently taken; between 0 and capacity, moved only by an atomic claim or release. |
| resource_identifier | character varying | no |  | identifier | Opaque external identifier of the resource, unique within a tenant. |
| resource_type | character varying | no |  | code | Kind of resource, a code registered in Corvid::ResourceTypeRegistry (built in housing_unit, treatment_bed, in_home_support_slot; hosts may register more). |
| tenant_identifier | character varying | no |  | identifier | Tenant the resource belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_tasks

A work item on a polymorphic record (a case or a referral), optionally a named workflow milestone.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| assignee_identifier | character varying | yes |  | identifier | Opaque practitioner token of the assignee. |
| completed_at | timestamp(6) without time zone | yes |  | value | When the task was completed. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| description | character varying | yes |  | value | What the task is; required on save. |
| documentation_requirements_token | character varying | yes |  | token | Vault token for the documentation requirements. |
| due_at | timestamp(6) without time zone | yes |  | value | When the task is due. |
| facility_identifier | character varying | yes |  | identifier | Facility the task belongs to, when set. |
| milestone_key | character varying | yes |  | value | Key of the workflow milestone; unique per record when set. |
| milestone_position | integer | yes |  | value | Order of the milestone in its workflow. |
| notes_token | character varying | yes |  | token | Vault token for task notes. |
| priority | character varying | no |  | code | Task priority (routine, urgent, asap, stat). |
| required | boolean | yes |  | value | Whether the milestone is required. |
| status | character varying | no |  | code | Task state (pending, in_progress, completed, cancelled, on_hold). |
| task_type | character varying | yes |  | code | Community Health Representative work type (home_visit, transport, outreach, education); null for an untyped task. |
| taskable_id | bigint | no |  | identifier | Id of the record the task is on. |
| taskable_type | character varying | no |  | value | Class name of the record the task is on. |
| tenant_identifier | character varying | no |  | identifier | Tenant the task belongs to. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |

## corvid_zip_cbsa_crosswalks

CMS ZIP code to wage area by federal fiscal year; one wage area per ZIP per year.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| cbsa | character varying | no |  | code | Wage area, a five-digit CBSA (urban) or two-digit CMS state code (rural). |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| fiscal_year | integer | no |  | value | Federal fiscal year of the mapping. |
| release_label | character varying | yes |  | value | Label of the CMS release the row was loaded from. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| zip | character varying | no |  | code | Five-digit ZIP code. |

## corvid_zip_localities

ZIP code to CMS Physician Fee Schedule locality, from the CMS locality file.

| Column | Type | Null | Foreign key | Marking | Description |
|---|---|---|---|---|---|
| id | bigint | no |  | identifier | Primary key. |
| created_at | timestamp(6) without time zone | no |  | value | Row creation time. |
| locality | character varying | no |  | code | CMS Physician Fee Schedule locality code. |
| locality_name | character varying | yes |  | value | CMS name of the locality. |
| state | character varying | yes |  | code | State code of the locality. |
| updated_at | timestamp(6) without time zone | no |  | value | Row last-update time. |
| zip_code | character varying | no |  | code | Five-digit ZIP code; unique. |

## ADR 0003 exceptions

Columns that carry a disclosed ADR 0003 exception, with the reason.

- `corvid_care_teams.name`: Team label written by the host app, not by the engine; the row has no patient key, but the code does not constrain the text, so it does not show the column is PHI-free.
- `corvid_fee_schedules.name`: Schedule label written by the host app, not by the engine; the row has no patient key, but the code does not constrain the text, so it does not show the column is PHI-free.
- `corvid_fmap_rules.notes`: Global reference data with no tenant or patient key; FmapRuleLoader fills it from lib/corvid/data/fmap_rules.yml with statutory explanation, so no patient is linked to a row.
- `corvid_prc_overpayment_analyses.notes`: Unconstrained free text. PrcOverpaymentAnalyzer writes it from templates that embed the obligation's procedure code, DRG or APC, locality and service date, on a row linked to an obligation carrying a patient DFN; may hold PHI; violates ADR 0003 until removed or tokenized.
