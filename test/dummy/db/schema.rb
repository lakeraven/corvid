# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2027_01_01_000001) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "corvid_after_hours_intakes", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "intake_identifier", null: false
    t.datetime "received_at", null: false
    t.date "service_date", null: false
    t.string "patient_name_token", null: false
    t.string "date_of_birth_token", null: false
    t.string "vendor_token", null: false
    t.string "callback_number_token", null: false
    t.string "emergency_nature_token", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["intake_identifier"], name: "idx_corvid_after_hours_intakes_intake_identifier", unique: true
    t.index ["tenant_identifier", "facility_identifier", "received_at"], name: "idx_corvid_after_hours_intakes_tenant_facility_received_at"
    t.index ["tenant_identifier", "received_at"], name: "idx_corvid_after_hours_intakes_tenant_received_at"
    t.check_constraint "btrim(callback_number_token::text) <> ''::text", name: "corvid_after_hours_intakes_callback_number_token_present_check"
    t.check_constraint "btrim(date_of_birth_token::text) <> ''::text", name: "corvid_after_hours_intakes_date_of_birth_token_present_check"
    t.check_constraint "btrim(emergency_nature_token::text) <> ''::text", name: "corvid_after_hours_intakes_emergency_nature_token_present_check"
    t.check_constraint "btrim(intake_identifier::text) <> ''::text", name: "corvid_after_hours_intakes_intake_identifier_present_check"
    t.check_constraint "btrim(patient_name_token::text) <> ''::text", name: "corvid_after_hours_intakes_patient_name_token_present_check"
    t.check_constraint "btrim(vendor_token::text) <> ''::text", name: "corvid_after_hours_intakes_vendor_token_present_check"
  end

  create_table "corvid_alternate_resource_checks", force: :cascade do |t|
    t.bigint "prc_referral_id", null: false
    t.string "resource_type", null: false
    t.string "status", default: "not_checked", null: false
    t.datetime "checked_at"
    t.string "policy_token"
    t.string "group_number"
    t.string "payer_token"
    t.date "coverage_start"
    t.date "coverage_end"
    t.string "response_data_token"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "eligibility_group"
    t.string "eligibility_group_source"
    t.datetime "eligibility_group_set_at"
    t.date "renewal_date"
    t.datetime "eligibility_group_as_of"
    t.index ["prc_referral_id", "resource_type"], name: "idx_corvid_arc_referral_type", unique: true
    t.index ["prc_referral_id"], name: "index_corvid_alternate_resource_checks_on_prc_referral_id"
    t.check_constraint "eligibility_group IS NULL AND eligibility_group_set_at IS NULL OR eligibility_group IS NOT NULL AND eligibility_group_set_at IS NOT NULL", name: "corvid_arc_eligibility_group_set_at_check"
    t.check_constraint "eligibility_group IS NULL AND eligibility_group_source IS NULL OR eligibility_group IS NOT NULL AND eligibility_group_source IS NOT NULL", name: "corvid_arc_eligibility_group_pair_check"
    t.check_constraint "eligibility_group IS NULL OR (eligibility_group::text = ANY (ARRAY['expansion_adult'::character varying, 'waiver_adult'::character varying, 'other'::character varying, 'unknown'::character varying]::text[]))", name: "corvid_arc_eligibility_group_check"
    t.check_constraint "eligibility_group IS NULL OR resource_type::text = 'medicaid'::text", name: "corvid_arc_eligibility_group_medicaid_only_check"
    t.check_constraint "eligibility_group_source IS NULL OR (eligibility_group_source::text = ANY (ARRAY['eligibility_response'::character varying, 'state_case_data'::character varying, 'registration'::character varying, 'staff_entry'::character varying, 'inferred'::character varying]::text[]))", name: "corvid_arc_eligibility_group_source_check"
    t.check_constraint "eligibility_group_as_of IS NULL OR eligibility_group_source IS NOT NULL AND (eligibility_group_source::text = ANY (ARRAY['eligibility_response'::character varying, 'state_case_data'::character varying, 'registration'::character varying]::text[]))", name: "corvid_arc_eligibility_group_as_of_stated_source_check"
    t.check_constraint "resource_type::text = ANY (ARRAY['medicare_a'::character varying, 'medicare_b'::character varying, 'medicare_d'::character varying, 'medicaid'::character varying, 'va_benefits'::character varying, 'private_insurance'::character varying, 'workers_comp'::character varying, 'auto_insurance'::character varying, 'liability_coverage'::character varying, 'state_program'::character varying, 'tribal_program'::character varying, 'charity_care'::character varying]::text[])", name: "corvid_arc_resource_type_check"
    t.check_constraint "status::text = ANY (ARRAY['not_checked'::character varying, 'checking'::character varying, 'enrolled'::character varying, 'not_enrolled'::character varying, 'denied'::character varying, 'exhausted'::character varying, 'pending_enrollment'::character varying, 'coordinated'::character varying]::text[])", name: "corvid_arc_status_check"
  end

  create_table "corvid_api_call_logs", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "api_name", null: false
    t.string "endpoint", null: false
    t.string "patient_identifier"
    t.string "app_identifier"
    t.datetime "called_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "api_name", "called_at", "app_identifier"], name: "idx_corvid_api_calls_tenant_api_time_app"
    t.index ["tenant_identifier", "api_name", "called_at", "patient_identifier"], name: "idx_corvid_api_calls_tenant_api_time_patient"
    t.index ["tenant_identifier", "api_name", "endpoint", "called_at"], name: "idx_corvid_api_calls_tenant_api_endpoint_time"
    t.check_constraint "api_name::text = ANY (ARRAY['pas'::character varying, 'patient_access'::character varying, 'provider_access'::character varying, 'payer_to_payer'::character varying]::text[])", name: "corvid_api_call_logs_api_name_check"
  end

  create_table "corvid_api_call_rollup_periods", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.integer "year", null: false
    t.integer "month", null: false
    t.boolean "complete", default: false, null: false
    t.bigint "source_calls", null: false
    t.datetime "rolled_up_at", null: false
    t.string "time_zone", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "year", "month"], name: "idx_corvid_api_call_rollup_periods_key", unique: true
    t.check_constraint "month >= 1 AND month <= 12", name: "corvid_api_call_rollup_periods_month_check"
    t.check_constraint "source_calls >= 0", name: "corvid_api_call_rollup_periods_source_calls_check"
  end

  create_table "corvid_api_call_rollups", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "api_name", null: false
    t.string "endpoint", null: false
    t.integer "year", null: false
    t.integer "month", null: false
    t.bigint "total_calls", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "api_name", "endpoint", "year", "month"], name: "idx_corvid_api_call_rollups_key", unique: true
    t.check_constraint "api_name::text = ANY (ARRAY['pas'::character varying, 'patient_access'::character varying, 'provider_access'::character varying, 'payer_to_payer'::character varying]::text[])", name: "corvid_api_call_rollups_api_name_check"
    t.check_constraint "month >= 1 AND month <= 12", name: "corvid_api_call_rollups_month_check"
    t.check_constraint "total_calls >= 0", name: "corvid_api_call_rollups_total_calls_check"
  end

  create_table "corvid_asc_conversion_factors", force: :cascade do |t|
    t.integer "calendar_year", null: false
    t.string "locality", null: false
    t.decimal "conversion_factor", precision: 12, scale: 4, null: false
    t.string "release_label"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["calendar_year", "locality"], name: "idx_corvid_asc_conversion_factors_cy_locality", unique: true
  end

  create_table "corvid_asc_facilities", force: :cascade do |t|
    t.string "ccn"
    t.string "npi"
    t.string "facility_name"
    t.date "effective_date", null: false
    t.date "end_date"
    t.string "source_release"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["ccn", "effective_date"], name: "idx_corvid_asc_ccn_effective", unique: true, where: "(ccn IS NOT NULL)"
    t.index ["npi", "effective_date"], name: "idx_corvid_asc_npi_effective", unique: true, where: "(npi IS NOT NULL)"
  end

  create_table "corvid_asc_hcpcs_rates", force: :cascade do |t|
    t.integer "calendar_year", null: false
    t.string "hcpcs_code", null: false
    t.string "payment_indicator"
    t.decimal "payment_weight", precision: 10, scale: 4, null: false
    t.string "release_label"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["calendar_year", "hcpcs_code"], name: "idx_corvid_asc_hcpcs_rates_cy_hcpcs", unique: true
  end

  create_table "corvid_billing_transactions", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "transaction_type", null: false
    t.string "direction", default: "outbound", null: false
    t.string "status", default: "pending", null: false
    t.string "reference_identifier"
    t.string "patient_identifier"
    t.string "request_token"
    t.string "response_token"
    t.string "error_message"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "reference_identifier"], name: "idx_on_tenant_identifier_reference_identifier_6214d6a05c"
    t.index ["tenant_identifier", "transaction_type"], name: "idx_on_tenant_identifier_transaction_type_c3e90efcf5"
    t.check_constraint "direction::text = ANY (ARRAY['inbound'::character varying, 'outbound'::character varying]::text[])", name: "corvid_billing_tx_direction_check"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying, 'completed'::character varying, 'failed'::character varying]::text[])", name: "corvid_billing_tx_status_check"
    t.check_constraint "transaction_type::text = ANY (ARRAY['eligibility'::character varying, 'claim'::character varying, 'claim_status'::character varying, 'remittance'::character varying, 'payment'::character varying]::text[])", name: "corvid_billing_tx_type_check"
  end

  create_table "corvid_cah_facilities", force: :cascade do |t|
    t.string "ccn"
    t.string "npi"
    t.string "facility_name"
    t.date "effective_date", null: false
    t.date "end_date"
    t.string "source_release"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["ccn", "effective_date"], name: "idx_corvid_cah_ccn_effective", unique: true, where: "(ccn IS NOT NULL)"
    t.index ["npi", "effective_date"], name: "idx_corvid_cah_npi_effective", unique: true, where: "(npi IS NOT NULL)"
  end

  create_table "corvid_care_team_members", force: :cascade do |t|
    t.bigint "care_team_id", null: false
    t.string "practitioner_identifier", null: false
    t.string "role"
    t.boolean "lead", default: false
    t.date "start_date"
    t.date "end_date"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["care_team_id", "practitioner_identifier"], name: "idx_corvid_ctm_team_practitioner", unique: true
    t.index ["care_team_id"], name: "index_corvid_care_team_members_on_care_team_id"
    t.index ["practitioner_identifier"], name: "index_corvid_care_team_members_on_practitioner_identifier"
  end

  create_table "corvid_care_teams", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "name", null: false
    t.text "description"
    t.string "status", default: "active", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "facility_identifier"], name: "idx_on_tenant_identifier_facility_identifier_6f25172ef7"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying, 'inactive'::character varying]::text[])", name: "corvid_care_teams_status_check"
  end

  create_table "corvid_case_outcomes", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "case_id", null: false
    t.string "program_code", null: false
    t.string "outcome_code", null: false
    t.date "outcome_on", null: false
    t.string "recorded_by_identifier", null: false
    t.string "source", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["case_id"], name: "index_corvid_case_outcomes_on_case_id"
    t.index ["tenant_identifier", "case_id", "outcome_on"], name: "idx_corvid_case_outcomes_tenant_case_outcome_on"
    t.check_constraint "btrim(outcome_code::text) <> ''::text", name: "corvid_case_outcomes_outcome_code_present_check"
    t.check_constraint "btrim(program_code::text) <> ''::text", name: "corvid_case_outcomes_program_code_present_check"
    t.check_constraint "btrim(recorded_by_identifier::text) <> ''::text", name: "corvid_case_outcomes_recorded_by_present_check"
    t.check_constraint "outcome_on >= '2000-01-01'::date", name: "corvid_case_outcomes_outcome_on_check"
    t.check_constraint "source::text = ANY (ARRAY['staff_entry'::character varying, 'outcome_event'::character varying]::text[])", name: "corvid_case_outcomes_source_check"
  end

  create_table "corvid_case_programs", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "case_id", null: false
    t.string "program_code", null: false
    t.string "enrollment_status", default: "active", null: false
    t.date "enrollment_date", null: false
    t.date "disenrollment_date"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["case_id", "program_code"], name: "idx_corvid_case_programs_case_code", unique: true
    t.index ["case_id"], name: "index_corvid_case_programs_on_case_id"
    t.index ["tenant_identifier", "enrollment_status"], name: "idx_corvid_case_programs_tenant_status"
    t.index ["tenant_identifier", "facility_identifier"], name: "idx_corvid_case_programs_tenant_facility"
    t.check_constraint "enrollment_status::text = ANY (ARRAY['active'::character varying, 'inactive'::character varying, 'pending'::character varying, 'terminated'::character varying]::text[])", name: "corvid_case_programs_enrollment_status_check"
  end

  create_table "corvid_cases", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "care_team_id"
    t.string "patient_identifier", null: false
    t.string "status", default: "active", null: false
    t.string "notes_token"
    t.string "conditions_token"
    t.string "lifecycle_status", default: "intake", null: false
    t.string "program_data_token"
    t.datetime "intake_at"
    t.datetime "closed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "care_setting"
    t.string "community_identifier"
    t.index ["care_team_id"], name: "index_corvid_cases_on_care_team_id"
    t.index ["tenant_identifier", "care_setting", "community_identifier"], name: "idx_corvid_cases_tenant_care_setting_community"
    t.index ["tenant_identifier", "facility_identifier", "patient_identifier"], name: "idx_on_tenant_identifier_facility_identifier_patien_a3dd76b8ca"
    t.index ["tenant_identifier", "status"], name: "index_corvid_cases_on_tenant_identifier_and_status"
    t.check_constraint "COALESCE(care_setting IS NULL AND community_identifier IS NULL OR care_setting IS NOT NULL AND care_setting::text = 'facility'::text AND facility_identifier IS NOT NULL AND facility_identifier::text ~ '[^[:space:]]'::text AND community_identifier IS NULL OR care_setting IS NOT NULL AND care_setting::text = 'community'::text AND facility_identifier IS NULL AND community_identifier IS NOT NULL AND community_identifier::text ~ '[^[:space:]]'::text AND community_identifier::text !~ '^[[:space:]]|[[:space:]]$'::text, false)", name: "corvid_cases_care_setting_shape_check"
    t.check_constraint "care_setting IS NULL OR (care_setting::text = ANY (ARRAY['facility'::character varying, 'community'::character varying]::text[]))", name: "corvid_cases_care_setting_check"
    t.check_constraint "lifecycle_status::text = ANY (ARRAY['intake'::character varying, 'active_followup'::character varying, 'closure'::character varying, 'closed'::character varying]::text[])", name: "corvid_cases_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying, 'inactive'::character varying, 'closed'::character varying]::text[])", name: "corvid_cases_status_check"
  end

  create_table "corvid_claim_submissions", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "patient_identifier", null: false
    t.string "referral_identifier"
    t.string "claim_identifier"
    t.string "claim_type", default: "professional", null: false
    t.string "status", default: "draft", null: false
    t.bigint "billed_amount_cents"
    t.bigint "paid_amount_cents"
    t.bigint "adjustment_amount_cents"
    t.bigint "patient_responsibility_cents"
    t.bigint "state_share_cents"
    t.bigint "county_share_cents"
    t.string "currency_iso", limit: 3, default: "USD", null: false
    t.string "payer_identifier"
    t.string "payer_name_token"
    t.string "diagnosis_codes_token"
    t.string "procedure_codes_token"
    t.date "service_date"
    t.date "paid_date"
    t.datetime "submitted_at"
    t.datetime "last_checked_at"
    t.string "denial_reason_token"
    t.string "provider_identifier"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "prc_referral_id"
    t.string "rejection_reason_token"
    t.string "denial_reason_codes", default: [], null: false, array: true
    t.datetime "rejected_at"
    t.datetime "denied_at"
    t.index ["claim_identifier"], name: "index_corvid_claim_submissions_on_claim_identifier", unique: true
    t.index ["prc_referral_id"], name: "index_corvid_claim_submissions_on_prc_referral_id"
    t.index ["tenant_identifier", "patient_identifier"], name: "idx_on_tenant_identifier_patient_identifier_0a950bd516"
    t.index ["tenant_identifier", "status"], name: "index_corvid_claim_submissions_on_tenant_identifier_and_status"
    t.check_constraint "claim_type::text = ANY (ARRAY['professional'::character varying, 'institutional'::character varying, 'dental'::character varying]::text[])", name: "corvid_claim_submissions_type_check"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying, 'submitted'::character varying, 'accepted'::character varying, 'rejected'::character varying, 'paid'::character varying, 'denied'::character varying, 'appealed'::character varying, 'error'::character varying]::text[])", name: "corvid_claim_submissions_status_check"
  end

  create_table "corvid_cms_fee_schedule_releases", force: :cascade do |t|
    t.integer "year", null: false
    t.string "cms_release_tag", null: false
    t.string "source_checksum_sha256", null: false
    t.string "parser_version", null: false
    t.datetime "ingested_at", null: false
    t.integer "row_count", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["year"], name: "index_corvid_cms_fee_schedule_releases_on_year", unique: true
  end

  create_table "corvid_committee_reviews", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "prc_referral_id", null: false
    t.string "reviewer_identifier"
    t.date "committee_date"
    t.string "decision", default: "pending", null: false
    t.string "rationale_token"
    t.bigint "approved_amount_cents"
    t.bigint "requested_amount_cents"
    t.string "currency_iso", limit: 3, default: "USD", null: false
    t.string "attendees_token"
    t.string "documents_reviewed_token"
    t.string "conditions_token"
    t.string "appeal_instructions_token"
    t.date "appeal_deadline"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["committee_date"], name: "index_corvid_committee_reviews_on_committee_date"
    t.index ["prc_referral_id"], name: "index_corvid_committee_reviews_on_prc_referral_id"
    t.index ["tenant_identifier", "decision"], name: "idx_on_tenant_identifier_decision_51d5d49df2"
    t.check_constraint "decision::text = ANY (ARRAY['pending'::character varying, 'approved'::character varying, 'denied'::character varying, 'deferred'::character varying, 'modified'::character varying]::text[])", name: "corvid_committee_reviews_decision_check"
  end

  create_table "corvid_community_referral_transitions", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.bigint "community_referral_id", null: false
    t.integer "sequence", null: false
    t.string "from_status"
    t.string "to_status", null: false
    t.string "actor_identifier", null: false
    t.string "reason_code"
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["community_referral_id", "sequence"], name: "idx_corvid_community_referral_tx_referral_seq", unique: true
    t.index ["tenant_identifier", "community_referral_id"], name: "idx_corvid_community_referral_tx_tenant_referral"
    t.check_constraint "(sequence = 1) = (from_status IS NULL)", name: "corvid_community_referral_tx_sequence_from_check"
    t.check_constraint "COALESCE(from_status IS NULL AND to_status::text = 'initiated'::text OR from_status::text = 'initiated'::text AND (to_status::text = ANY (ARRAY['accepted'::character varying, 'declined'::character varying, 'unable_to_reach'::character varying]::text[])) OR from_status::text = 'accepted'::text AND (to_status::text = ANY (ARRAY['scheduled'::character varying, 'declined'::character varying, 'unable_to_reach'::character varying]::text[])) OR from_status::text = 'scheduled'::text AND (to_status::text = ANY (ARRAY['delivered'::character varying, 'declined'::character varying, 'unable_to_reach'::character varying]::text[])) OR from_status::text = 'delivered'::text AND to_status::text = 'outcome_recorded'::text, false)", name: "corvid_community_referral_tx_allowed_edge_check"
    t.check_constraint "btrim(actor_identifier::text) <> ''::text", name: "corvid_community_referral_tx_actor_present"
    t.check_constraint "btrim(tenant_identifier::text) <> ''::text", name: "corvid_community_referral_tx_tenant_present"
    t.check_constraint "from_status IS NULL OR (from_status::text = ANY (ARRAY['initiated'::character varying, 'accepted'::character varying, 'scheduled'::character varying, 'delivered'::character varying, 'outcome_recorded'::character varying, 'declined'::character varying, 'unable_to_reach'::character varying]::text[]))", name: "corvid_community_referral_tx_from_status_check"
    t.check_constraint "sequence >= 1", name: "corvid_community_referral_tx_sequence_check"
    t.check_constraint "to_status::text = 'declined'::text AND COALESCE(reason_code::text = ANY (ARRAY['client_declined'::character varying, 'capacity_full'::character varying, 'service_not_offered'::character varying, 'out_of_service_area'::character varying, 'other'::character varying]::text[]), false) OR to_status::text = 'unable_to_reach'::text AND COALESCE(reason_code::text = ANY (ARRAY['no_contact_after_attempts'::character varying, 'invalid_contact_information'::character varying, 'client_relocated'::character varying, 'other'::character varying]::text[]), false) OR (to_status::text <> ALL (ARRAY['declined'::character varying, 'unable_to_reach'::character varying]::text[])) AND reason_code IS NULL", name: "corvid_community_referral_tx_reason_code_check"
    t.check_constraint "to_status::text = ANY (ARRAY['initiated'::character varying, 'accepted'::character varying, 'scheduled'::character varying, 'delivered'::character varying, 'outcome_recorded'::character varying, 'declined'::character varying, 'unable_to_reach'::character varying]::text[])", name: "corvid_community_referral_tx_to_status_check"
  end

  create_table "corvid_community_referrals", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "referral_identifier", null: false
    t.string "patient_identifier", null: false
    t.string "receiving_organization_identifier", null: false
    t.string "status", default: "initiated", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "referral_identifier"], name: "idx_corvid_community_referrals_tenant_referral", unique: true
    t.index ["tenant_identifier", "status", "created_at"], name: "idx_corvid_community_referrals_tenant_status_created"
    t.check_constraint "btrim(patient_identifier::text) <> ''::text", name: "corvid_community_referrals_patient_id_present"
    t.check_constraint "btrim(receiving_organization_identifier::text) <> ''::text", name: "corvid_community_referrals_org_present_check"
    t.check_constraint "btrim(referral_identifier::text) <> ''::text", name: "corvid_community_referrals_referral_id_present"
    t.check_constraint "btrim(tenant_identifier::text) <> ''::text", name: "corvid_community_referrals_tenant_present"
    t.check_constraint "status::text = ANY (ARRAY['initiated'::character varying, 'accepted'::character varying, 'scheduled'::character varying, 'delivered'::character varying, 'outcome_recorded'::character varying, 'declined'::character varying, 'unable_to_reach'::character varying]::text[])", name: "corvid_community_referrals_status_check"
  end

  create_table "corvid_compensation_plan_components", force: :cascade do |t|
    t.bigint "compensation_plan_id", null: false
    t.string "tenant_identifier", null: false
    t.string "currency_iso", limit: 3, null: false
    t.string "kind", null: false
    t.bigint "amount_cents"
    t.string "period"
    t.decimal "rate_per_wrvu", precision: 12, scale: 4
    t.decimal "wrvu_threshold", precision: 12, scale: 2
    t.decimal "collections_fraction", precision: 7, scale: 6
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["compensation_plan_id", "kind"], name: "idx_corvid_compensation_plan_components_plan_kind", unique: true, where: "((kind)::text <> 'fixed_adjustment'::text)"
    t.index ["compensation_plan_id"], name: "idx_corvid_compensation_plan_components_plan"
    t.check_constraint "btrim(tenant_identifier::text) <> ''::text", name: "corvid_compensation_plan_components_tenant_present"
    t.check_constraint "currency_iso::text ~ '^[A-Z]{3}$'::text", name: "corvid_compensation_plan_components_currency_iso_check"
    t.check_constraint "kind::text = 'base_salary'::text AND amount_cents IS NOT NULL AND amount_cents >= 0 AND period IS NOT NULL AND (period::text = ANY (ARRAY['weekly'::character varying::text, 'biweekly'::character varying::text, 'semimonthly'::character varying::text, 'monthly'::character varying::text, 'annual'::character varying::text])) AND rate_per_wrvu IS NULL AND wrvu_threshold IS NULL AND collections_fraction IS NULL OR kind::text = 'wrvu_rate'::text AND rate_per_wrvu IS NOT NULL AND rate_per_wrvu >= 0::numeric AND rate_per_wrvu <= 99999999.9999 AND wrvu_threshold IS NOT NULL AND wrvu_threshold >= 0::numeric AND wrvu_threshold <= 9999999999.99 AND amount_cents IS NULL AND period IS NULL AND collections_fraction IS NULL OR kind::text = 'collections_percentage'::text AND collections_fraction IS NOT NULL AND collections_fraction > 0::numeric AND collections_fraction <= 1::numeric AND amount_cents IS NULL AND period IS NULL AND rate_per_wrvu IS NULL AND wrvu_threshold IS NULL OR kind::text = 'per_encounter'::text AND amount_cents IS NOT NULL AND amount_cents >= 0 AND period IS NULL AND rate_per_wrvu IS NULL AND wrvu_threshold IS NULL AND collections_fraction IS NULL OR kind::text = 'per_shift'::text AND amount_cents IS NOT NULL AND amount_cents >= 0 AND period IS NULL AND rate_per_wrvu IS NULL AND wrvu_threshold IS NULL AND collections_fraction IS NULL OR kind::text = 'fixed_adjustment'::text AND amount_cents IS NOT NULL AND amount_cents <> 0 AND period IS NULL AND rate_per_wrvu IS NULL AND wrvu_threshold IS NULL AND collections_fraction IS NULL", name: "corvid_compensation_plan_components_kind_fields_check"
    t.check_constraint "kind::text = ANY (ARRAY['base_salary'::character varying::text, 'wrvu_rate'::character varying::text, 'collections_percentage'::character varying::text, 'per_encounter'::character varying::text, 'per_shift'::character varying::text, 'fixed_adjustment'::character varying::text])", name: "corvid_compensation_plan_components_kind_check"
  end

  create_table "corvid_compensation_plans", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "provider_token", null: false
    t.integer "version", null: false
    t.date "effective_on", null: false
    t.string "currency_iso", limit: 3, default: "USD", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["id", "tenant_identifier", "currency_iso"], name: "idx_corvid_compensation_plans_id_tenant_currency", unique: true
    t.index ["tenant_identifier", "provider_token", "version"], name: "idx_corvid_compensation_plans_tenant_provider_version", unique: true
    t.check_constraint "btrim(tenant_identifier::text) <> ''::text", name: "corvid_compensation_plans_tenant_present"
    t.check_constraint "currency_iso::text ~ '^[A-Z]{3}$'::text", name: "corvid_compensation_plans_currency_iso_check"
    t.check_constraint "isfinite(effective_on)", name: "corvid_compensation_plans_effective_on_finite_check"
    t.check_constraint "provider_token::text ~ '^[A-Za-z0-9._-]{1,64}$'::text", name: "corvid_compensation_plans_provider_token_shape_check"
    t.check_constraint "version > 0", name: "corvid_compensation_plans_version_check"
  end

  create_table "corvid_determinations", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "determinable_type", null: false
    t.bigint "determinable_id", null: false
    t.string "determined_by_identifier"
    t.string "decision_method", null: false
    t.string "outcome", null: false
    t.string "reasons_token"
    t.string "determination_data_token"
    t.datetime "determined_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["determinable_type", "determinable_id"], name: "idx_on_determinable_type_determinable_id_6da50e3199"
    t.index ["determinable_type", "determinable_id"], name: "index_corvid_determinations_on_determinable"
    t.index ["determined_at"], name: "index_corvid_determinations_on_determined_at"
    t.index ["tenant_identifier", "outcome"], name: "index_corvid_determinations_on_tenant_identifier_and_outcome"
    t.check_constraint "decision_method::text = ANY (ARRAY['automated'::character varying, 'staff_review'::character varying, 'committee_review'::character varying]::text[])", name: "corvid_determinations_method_check"
    t.check_constraint "outcome::text = ANY (ARRAY['approved'::character varying, 'denied'::character varying, 'deferred'::character varying, 'pending_review'::character varying]::text[])", name: "corvid_determinations_outcome_check"
  end

  create_table "corvid_eligibility_checklists", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "prc_referral_id", null: false
    t.boolean "application_complete", default: false, null: false
    t.datetime "application_completed_at"
    t.string "application_completed_by_identifier"
    t.boolean "identity_verified", default: false, null: false
    t.datetime "identity_verified_at"
    t.string "identity_verification_source"
    t.boolean "insurance_verified", default: false, null: false
    t.datetime "insurance_verified_at"
    t.string "insurance_verification_source"
    t.boolean "residency_verified", default: false, null: false
    t.datetime "residency_verified_at"
    t.string "residency_verification_source"
    t.boolean "enrollment_verified", default: false, null: false
    t.datetime "enrollment_verified_at"
    t.string "enrollment_verification_source"
    t.boolean "clinical_necessity_documented", default: false, null: false
    t.datetime "clinical_necessity_documented_at"
    t.string "clinical_necessity_documentation_source"
    t.boolean "management_approved", default: false, null: false
    t.datetime "management_approved_at"
    t.string "management_approved_by_identifier"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["prc_referral_id"], name: "idx_corvid_elig_checklists_referral_unique", unique: true
    t.index ["tenant_identifier", "facility_identifier"], name: "idx_corvid_elig_checklists_tenant_facility"
  end

  create_table "corvid_facility_authorities", force: :cascade do |t|
    t.boolean "air_eligible", default: false, null: false
    t.string "authority_type", null: false
    t.datetime "created_at", null: false
    t.date "effective_on", null: false
    t.date "expires_on"
    t.string "facility_identifier", null: false
    t.string "four_walls_exception_basis"
    t.string "service_area"
    t.string "tenant_identifier", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "facility_identifier"], name: "idx_corvid_facility_authorities_tenant_facility"
    t.check_constraint "authority_type::text = ANY (ARRAY['ihs_direct'::character varying, 'contract_638'::character varying, 'compact_638'::character varying, 'uio'::character varying, 'fqhc'::character varying, 'other'::character varying]::text[])", name: "corvid_facility_authorities_type_check"
  end

  create_table "corvid_fee_schedule_entries", force: :cascade do |t|
    t.string "cpt_code", null: false
    t.string "locality", null: false
    t.date "effective_date", null: false
    t.decimal "work_rvu", precision: 8, scale: 4
    t.decimal "pe_rvu", precision: 8, scale: 4
    t.decimal "mp_rvu", precision: 8, scale: 4
    t.decimal "conversion_factor", precision: 8, scale: 4
    t.decimal "work_gpci", precision: 8, scale: 4
    t.decimal "pe_gpci", precision: 8, scale: 4
    t.decimal "mp_gpci", precision: 8, scale: 4
    t.string "description"
    t.string "release_label"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["cpt_code", "locality", "effective_date"], name: "idx_corvid_fee_schedule_unique", unique: true
    t.index ["cpt_code"], name: "index_corvid_fee_schedule_entries_on_cpt_code"
    t.index ["effective_date"], name: "index_corvid_fee_schedule_entries_on_effective_date"
  end

  create_table "corvid_fee_schedules", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "name", null: false
    t.string "program"
    t.date "effective_date"
    t.date "end_date"
    t.string "tiers_token"
    t.boolean "active", default: true
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "facility_identifier"], name: "idx_on_tenant_identifier_facility_identifier_4bbe5beaee"
    t.index ["tenant_identifier", "program"], name: "index_corvid_fee_schedules_on_tenant_identifier_and_program"
  end

  create_table "corvid_fmap_determinations", force: :cascade do |t|
    t.boolean "aian_verified", default: false, null: false
    t.string "best_available_category"
    t.string "best_available_rule_key"
    t.string "category", null: false
    t.string "claim_reference"
    t.string "coverage_group"
    t.datetime "created_at", null: false
    t.date "date_of_service", null: false
    t.string "determination_reason"
    t.datetime "determined_at", null: false
    t.string "encounter_identifier", null: false
    t.jsonb "evidence_refs", default: [], null: false
    t.string "facility_identifier"
    t.decimal "fmap_percent", precision: 5, scale: 2
    t.string "jurisdiction", null: false
    t.jsonb "missing_evidence", default: [], null: false
    t.string "person_identifier"
    t.string "received_through_basis"
    t.jsonb "rule_citations", default: [], null: false
    t.string "rule_key"
    t.bigint "state_share_delta_cents"
    t.bigint "superseded_by_id"
    t.string "tenant_identifier", null: false
    t.datetime "updated_at", null: false
    t.bigint "facility_authority_id"
    t.string "authority_type"
    t.index ["facility_authority_id"], name: "idx_corvid_fmap_determinations_authority"
    t.index ["superseded_by_id"], name: "idx_corvid_fmap_determinations_superseded_by", unique: true, where: "(superseded_by_id IS NOT NULL)"
    t.index ["tenant_identifier", "date_of_service"], name: "idx_corvid_fmap_determinations_tenant_dos"
    t.index ["tenant_identifier", "encounter_identifier"], name: "idx_corvid_fmap_determinations_tenant_encounter"
    t.check_constraint "authority_type IS NULL OR (authority_type::text = ANY (ARRAY['ihs_direct'::character varying, 'contract_638'::character varying, 'compact_638'::character varying, 'uio'::character varying, 'fqhc'::character varying, 'other'::character varying]::text[]))", name: "corvid_fmap_determinations_authority_type_check"
    t.check_constraint "best_available_category IS NULL OR (best_available_category::text = ANY (ARRAY['fmap_100_ihs_638'::character varying, 'fmap_100_cca'::character varying, 'fmap_100_uio'::character varying, 'fmap_90_expansion'::character varying, 'fmap_regular'::character varying, 'non_medicaid'::character varying]::text[]))", name: "corvid_fmap_determinations_best_category_check"
    t.check_constraint "category::text = ANY (ARRAY['fmap_100_ihs_638'::character varying, 'fmap_100_cca'::character varying, 'fmap_100_uio'::character varying, 'fmap_90_expansion'::character varying, 'fmap_regular'::character varying, 'non_medicaid'::character varying, 'undetermined'::character varying]::text[])", name: "corvid_fmap_determinations_category_check"
    t.check_constraint "coverage_group IS NULL OR (coverage_group::text = ANY (ARRAY['expansion_adult'::character varying, 'waiver_adult'::character varying, 'other'::character varying, 'unknown'::character varying]::text[]))", name: "corvid_fmap_determinations_coverage_group_check"
    t.check_constraint "category::text <> 'undetermined'::text OR rule_key IS NULL AND fmap_percent IS NULL AND determination_reason IS NOT NULL", name: "corvid_fmap_determinations_undetermined_check"
    t.check_constraint "determination_reason IS NULL OR (determination_reason::text = ANY (ARRAY['no_rules_in_force'::character varying, 'no_matching_rule'::character varying, 'unevidenced_100_percent'::character varying]::text[]))", name: "corvid_fmap_determinations_reason_check"
    t.check_constraint "jsonb_typeof(missing_evidence) = 'array'::text AND missing_evidence <@ '[\"evidence_refs\", \"aian_attestation\", \"received_through_basis\", \"aian_status_evidence\", \"care_coordination_agreement\", \"received_through_evidence\"]'::jsonb", name: "corvid_fmap_determinations_missing_evidence_check"
    t.check_constraint "jurisdiction::text ~ '^[A-Z]{2}$'::text", name: "corvid_fmap_determinations_jurisdiction_check"
    t.check_constraint "received_through_basis IS NULL OR (received_through_basis::text = ANY (ARRAY['facility_authority'::character varying, 'cca'::character varying]::text[]))", name: "corvid_fmap_determinations_basis_check"
  end

  create_table "corvid_fmap_rules", force: :cascade do |t|
    t.string "category", null: false
    t.string "coverage_group"
    t.datetime "created_at", null: false
    t.date "effective_on"
    t.date "expires_on"
    t.jsonb "facility_authority_types", default: [], null: false
    t.decimal "fmap_percent", precision: 5, scale: 2
    t.string "jurisdiction", default: "US", null: false
    t.text "notes"
    t.jsonb "received_through_bases", default: [], null: false
    t.boolean "requires_aian", default: false, null: false
    t.boolean "requires_received_through", default: false, null: false
    t.string "rule_key", null: false
    t.string "statutory_citation", null: false
    t.datetime "updated_at", null: false
    t.index ["jurisdiction", "effective_on"], name: "index_corvid_fmap_rules_on_jurisdiction_and_effective_on"
    t.index ["rule_key"], name: "index_corvid_fmap_rules_on_rule_key", unique: true
    t.check_constraint "category::text = ANY (ARRAY['fmap_100_ihs_638'::character varying, 'fmap_100_cca'::character varying, 'fmap_100_uio'::character varying, 'fmap_90_expansion'::character varying, 'fmap_regular'::character varying, 'non_medicaid'::character varying]::text[])", name: "corvid_fmap_rules_category_check"
    t.check_constraint "coverage_group IS NULL OR (coverage_group::text = ANY (ARRAY['expansion_adult'::character varying, 'waiver_adult'::character varying, 'other'::character varying]::text[]))", name: "corvid_fmap_rules_coverage_group_check"
  end

  create_table "corvid_ipps_drg_weights", force: :cascade do |t|
    t.integer "fiscal_year", null: false
    t.string "drg_code", null: false
    t.decimal "relative_weight", precision: 8, scale: 4, null: false
    t.string "release_label"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["fiscal_year", "drg_code"], name: "idx_corvid_ipps_drg_weights_fy_drg", unique: true
  end

  create_table "corvid_ipps_hospital_rates", force: :cascade do |t|
    t.integer "fiscal_year", null: false
    t.string "locality", null: false
    t.decimal "base_rate", precision: 12, scale: 2, null: false
    t.decimal "wage_index", precision: 8, scale: 4, default: "1.0", null: false
    t.string "release_label"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["fiscal_year", "locality"], name: "idx_corvid_ipps_hospital_rates_fy_locality", unique: true
  end

  create_table "corvid_isdeaa_cost_entries", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "program_identifier"
    t.string "cost_type", null: false
    t.date "period_start", null: false
    t.date "period_end", null: false
    t.bigint "amount_cents"
    t.string "source_note", null: false
    t.string "recorded_by_identifier", null: false
    t.bigint "corrects_entry_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["corrects_entry_id"], name: "index_corvid_isdeaa_cost_entries_on_corrects_entry_id", unique: true
    t.index ["tenant_identifier", "cost_type", "id"], name: "idx_corvid_isdeaa_costs_tenant_type_id", unique: true
    t.index ["tenant_identifier", "cost_type", "period_start"], name: "idx_corvid_isdeaa_costs_tenant_type_period"
    t.check_constraint "amount_cents IS NULL OR amount_cents >= 0", name: "corvid_isdeaa_cost_entries_amount_cents_check"
    t.check_constraint "btrim(recorded_by_identifier::text) <> ''::text", name: "corvid_isdeaa_cost_entries_recorded_by_check"
    t.check_constraint "btrim(source_note::text) <> ''::text", name: "corvid_isdeaa_cost_entries_source_note_check"
    t.check_constraint "cost_type::text <> 'csc'::text OR program_identifier IS NOT NULL AND btrim(program_identifier::text) <> ''::text", name: "corvid_isdeaa_cost_entries_csc_program_check"
    t.check_constraint "cost_type::text <> 'lease_105l'::text OR facility_identifier IS NOT NULL AND btrim(facility_identifier::text) <> ''::text", name: "corvid_isdeaa_cost_entries_lease_facility_check"
    t.check_constraint "cost_type::text = ANY (ARRAY['csc'::character varying, 'lease_105l'::character varying]::text[])", name: "corvid_isdeaa_cost_entries_cost_type_check"
    t.check_constraint "period_end >= period_start", name: "corvid_isdeaa_cost_entries_period_order_check"
  end

  create_table "corvid_medicaid_renewals", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "patient_identifier", null: false
    t.date "renewal_due_on"
    t.string "source", null: false
    t.date "as_of_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "patient_identifier", "as_of_on"], name: "idx_corvid_medicaid_renewals_tenant_patient_as_of"
    t.index ["tenant_identifier", "renewal_due_on"], name: "idx_corvid_medicaid_renewals_tenant_renewal_due"
    t.check_constraint "as_of_on >= '2000-01-01'::date", name: "corvid_medicaid_renewals_as_of_on_check"
    t.check_constraint "btrim(patient_identifier::text) <> ''::text", name: "corvid_medicaid_renewals_patient_identifier_present_check"
    t.check_constraint "facility_identifier IS NULL OR btrim(facility_identifier::text) <> ''::text", name: "corvid_medicaid_renewals_facility_identifier_present_check"
    t.check_constraint "renewal_due_on IS NULL OR renewal_due_on >= '2000-01-01'::date AND renewal_due_on <= (as_of_on + 'P2Y'::interval)::date", name: "corvid_medicaid_renewals_renewal_due_on_check"
    t.check_constraint "source::text = ANY (ARRAY['eligibility_response'::character varying, 'state_case_data'::character varying, 'staff_entry'::character varying]::text[])", name: "corvid_medicaid_renewals_source_check"
  end

  create_table "corvid_network_providers", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "practitioner_identifier", null: false
    t.string "specialty_code"
    t.boolean "accepts_ihs_chs"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "practitioner_identifier"], name: "idx_corvid_network_providers_tenant_practitioner", unique: true
    t.check_constraint "practitioner_identifier::text ~ '^\\S(.*\\S)?$'::text", name: "corvid_network_providers_practitioner_present_check"
    t.check_constraint "specialty_code IS NULL OR specialty_code::text ~ '^\\S(.*\\S)?$'::text", name: "corvid_network_providers_specialty_code_check"
    t.check_constraint "tenant_identifier::text ~ '\\S'::text", name: "corvid_network_providers_tenant_present_check"
  end

  create_table "corvid_npi_ccn_crosswalks", force: :cascade do |t|
    t.string "npi", null: false
    t.string "ccn", null: false
    t.date "effective_date"
    t.date "end_date"
    t.string "source_release"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["ccn"], name: "index_corvid_npi_ccn_crosswalks_on_ccn"
    t.index ["npi"], name: "index_corvid_npi_ccn_crosswalks_on_npi"
    t.index ["source_release", "npi", "ccn", "effective_date"], name: "idx_corvid_npi_ccn_crosswalks_unique", unique: true
  end

  create_table "corvid_opps_apc_weights", force: :cascade do |t|
    t.integer "calendar_year", null: false
    t.string "apc_code", null: false
    t.decimal "relative_weight", precision: 8, scale: 4, null: false
    t.string "release_label"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["calendar_year", "apc_code"], name: "idx_corvid_opps_apc_weights_cy_apc", unique: true
  end

  create_table "corvid_opps_conversion_factors", force: :cascade do |t|
    t.integer "calendar_year", null: false
    t.string "locality", null: false
    t.decimal "conversion_factor", precision: 12, scale: 4, null: false
    t.string "release_label"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["calendar_year", "locality"], name: "idx_corvid_opps_conversion_factors_cy_locality", unique: true
  end

  create_table "corvid_patient_notifications", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "prc_referral_id", null: false
    t.string "kind", null: false
    t.string "referral_status", null: false
    t.text "next_steps", null: false
    t.string "explanation_token"
    t.text "appeal_info"
    t.string "documentation_request_identifier"
    t.string "document_types", default: [], array: true
    t.string "idempotency_key", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["idempotency_key"], name: "idx_corvid_patient_notifications_idempotency_key", unique: true
    t.index ["prc_referral_id"], name: "index_corvid_patient_notifications_on_prc_referral_id"
    t.index ["tenant_identifier", "prc_referral_id"], name: "idx_corvid_patient_notifications_tenant_referral"
    t.check_constraint "document_types <@ ARRAY['proof_of_residency'::character varying, 'proof_of_tribal_affiliation'::character varying, 'alternate_resource_determination'::character varying, 'insurance_card'::character varying, 'income_verification'::character varying] AND array_position(document_types, NULL::character varying) IS NULL", name: "corvid_patient_notifications_document_types_check"
    t.check_constraint "kind::text = 'documentation_needed'::text AND COALESCE(btrim(documentation_request_identifier::text), ''::text) <> ''::text AND COALESCE(cardinality(document_types), 0) > 0 OR kind::text <> 'documentation_needed'::text AND COALESCE(btrim(documentation_request_identifier::text), ''::text) = ''::text AND COALESCE(cardinality(document_types), 0) = 0", name: "corvid_patient_notifications_documentation_fields_check"
    t.check_constraint "kind::text = 'referral_denied'::text AND COALESCE(btrim(explanation_token::text), ''::text) <> ''::text AND COALESCE(btrim(appeal_info), ''::text) <> ''::text OR kind::text <> 'referral_denied'::text AND COALESCE(btrim(explanation_token::text), ''::text) = ''::text AND COALESCE(btrim(appeal_info), ''::text) = ''::text", name: "corvid_patient_notifications_denial_fields_check"
    t.check_constraint "kind::text = ANY (ARRAY['referral_submitted'::character varying, 'referral_approved'::character varying, 'referral_denied'::character varying, 'documentation_needed'::character varying]::text[])", name: "corvid_patient_notifications_kind_check"
  end

  create_table "corvid_payments", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "patient_identifier", null: false
    t.string "payment_identifier"
    t.bigint "amount_cents", null: false
    t.string "currency_iso", limit: 3, default: "USD", null: false
    t.string "status", default: "pending", null: false
    t.string "description"
    t.string "claim_submission_identifier"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "receipt_url"
    t.index ["payment_identifier"], name: "index_corvid_payments_on_payment_identifier", unique: true
    t.index ["tenant_identifier", "patient_identifier"], name: "idx_on_tenant_identifier_patient_identifier_238e33c764"
    t.index ["tenant_identifier", "status"], name: "index_corvid_payments_on_tenant_identifier_and_status"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying, 'processing'::character varying, 'succeeded'::character varying, 'failed'::character varying, 'refunded'::character varying]::text[])", name: "corvid_payments_status_check"
  end

  create_table "corvid_prc_eligibility_decisions", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "person_identifier", null: false
    t.string "facility_identifier", null: false
    t.string "decided_by_identifier"
    t.datetime "decided_at", null: false
    t.date "as_of_date", null: false
    t.boolean "eligible", null: false
    t.jsonb "reason_codes", default: [], null: false
    t.string "provider_source"
    t.string "provider_confidence"
    t.string "verification_snapshot_hash"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "verification_snapshot_key_version"
    t.index ["tenant_identifier", "decided_at"], name: "idx_corvid_prc_eligibility_decisions_tenant_decided_at"
    t.index ["tenant_identifier", "facility_identifier", "decided_at"], name: "idx_corvid_prc_elig_decisions_tenant_facility_decided"
    t.index ["tenant_identifier", "person_identifier", "decided_at"], name: "idx_corvid_prc_elig_decisions_tenant_person_decided"
    t.check_constraint "provider_confidence IS NULL OR (provider_confidence::text = ANY (ARRAY['verified'::character varying, 'stale'::character varying, 'unavailable'::character varying]::text[]))", name: "corvid_prc_eligibility_decisions_provider_confidence_check"
  end

  create_table "corvid_prc_obligations", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier", null: false
    t.string "obligation_id", null: false
    t.string "patient_dfn"
    t.string "vendor_id"
    t.string "procedure_code"
    t.date "service_date"
    t.string "status"
    t.bigint "billed_amount_cents"
    t.bigint "paid_amount_cents"
    t.bigint "savings_cents"
    t.bigint "balance_cents"
    t.string "currency_iso", limit: 3, default: "USD", null: false
    t.integer "fiscal_year"
    t.string "source_file"
    t.datetime "imported_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "fiscal_year"], name: "idx_on_tenant_identifier_fiscal_year_4256632613"
    t.index ["tenant_identifier", "obligation_id"], name: "idx_corvid_prc_obligations_tenant_oblig", unique: true
    t.index ["tenant_identifier", "service_date"], name: "idx_on_tenant_identifier_service_date_6d2dcaef53"
    t.index ["tenant_identifier", "vendor_id"], name: "idx_on_tenant_identifier_vendor_id_08d803412f"
  end

  create_table "corvid_prc_overpayment_analyses", force: :cascade do |t|
    t.bigint "prc_obligation_id", null: false
    t.string "tenant_identifier", null: false
    t.string "analyzer_version", null: false
    t.string "rate_source_release"
    t.string "payment_system"
    t.string "rate_source"
    t.string "recovery_confidence", null: false
    t.bigint "medicare_equivalent_cents"
    t.bigint "overpayment_cents"
    t.string "currency_iso", limit: 3, default: "USD", null: false
    t.text "notes"
    t.datetime "analyzed_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["prc_obligation_id", "analyzed_at"], name: "idx_corvid_prc_overpay_oblig_time"
    t.index ["prc_obligation_id"], name: "idx_corvid_prc_overpay_oblig"
    t.index ["tenant_identifier", "recovery_confidence"], name: "idx_corvid_prc_overpay_confidence"
    t.check_constraint "payment_system IS NULL OR (payment_system::text = ANY (ARRAY['pfs'::character varying, 'ipps'::character varying, 'asc'::character varying, 'opps'::character varying]::text[]))", name: "corvid_prc_overpayment_analyses_payment_system_check"
    t.check_constraint "recovery_confidence::text = ANY (ARRAY['clear'::character varying, 'stub_estimate'::character varying, 'no_rate_for_year'::character varying, 'unmapped_procedure'::character varying, 'unmapped_facility'::character varying, 'missing_service_date'::character varying]::text[])", name: "corvid_prc_overpayment_analyses_recovery_confidence_check"
  end

  create_table "corvid_prc_payments", force: :cascade do |t|
    t.bigint "prc_obligation_id", null: false
    t.string "tenant_identifier", null: false
    t.string "payment_id", null: false
    t.date "paid_date"
    t.bigint "amount_cents"
    t.string "currency_iso", limit: 3, default: "USD", null: false
    t.string "vendor_name"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["prc_obligation_id"], name: "idx_corvid_prc_payments_oblig"
    t.index ["tenant_identifier", "payment_id"], name: "idx_corvid_prc_payments_tenant_pmt", unique: true
  end

  create_table "corvid_prc_referrals", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "case_id", null: false
    t.string "referral_identifier", null: false
    t.string "status", default: "draft", null: false
    t.string "current_activity"
    t.string "authorization_number"
    t.integer "medical_priority"
    t.string "priority_system"
    t.bigint "estimated_cost_cents"
    t.string "currency_iso", limit: 3, default: "USD", null: false
    t.datetime "notification_date"
    t.boolean "emergency_flag", default: false
    t.string "deferred_reason_token"
    t.boolean "flagged_for_review", default: false
    t.string "late_notification_reason_token"
    t.datetime "late_notification_documented_at"
    t.string "late_notification_documented_by_identifier"
    t.boolean "exception_approved"
    t.string "exception_rationale_token"
    t.datetime "exception_reviewed_at"
    t.string "exception_reviewed_by_identifier"
    t.datetime "medical_priority_cached_at"
    t.datetime "authorization_number_cached_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "submitted_by_identifier"
    t.datetime "management_rejected_at"
    t.string "management_rejected_by_identifier"
    t.string "management_rejection_reason_token"
    t.datetime "submitted_at"
    t.datetime "decided_at"
    t.index ["case_id"], name: "index_corvid_prc_referrals_on_case_id"
    t.index ["tenant_identifier", "facility_identifier", "referral_identifier"], name: "idx_corvid_prc_referrals_tenant_referral", unique: true
    t.index ["tenant_identifier", "status"], name: "index_corvid_prc_referrals_on_tenant_identifier_and_status"
    t.check_constraint "priority_system IS NULL OR priority_system::text = 'corvid_v1'::text", name: "corvid_prc_referrals_priority_system_check"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying, 'submitted'::character varying, 'eligibility_review'::character varying, 'management_approval'::character varying, 'alternate_resource_review'::character varying, 'priority_assignment'::character varying, 'committee_review'::character varying, 'exception_review'::character varying, 'authorized'::character varying, 'denied'::character varying, 'deferred'::character varying, 'cancelled'::character varying]::text[])", name: "corvid_prc_referrals_status_check"
  end

  create_table "corvid_provider_credentials", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "provider_identifier", null: false
    t.string "npi", null: false
    t.string "payer_identifier", null: false
    t.string "enrollment_status", null: false
    t.date "npi_verified_on"
    t.date "effective_on", null: false
    t.date "expires_on", null: false
    t.date "as_of_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "provider_identifier", "payer_identifier", "as_of_on"], name: "idx_corvid_provider_credentials_tenant_provider_payer_as_of"
    t.check_constraint "as_of_on <= (created_at + 'P1D'::interval)::date", name: "corvid_provider_credentials_as_of_on_created_at_check"
    t.check_constraint "as_of_on >= '2000-01-01'::date", name: "corvid_provider_credentials_as_of_on_floor_check"
    t.check_constraint "btrim(payer_identifier::text) <> ''::text", name: "corvid_provider_credentials_payer_identifier_present_check"
    t.check_constraint "btrim(provider_identifier::text) <> ''::text", name: "corvid_provider_credentials_provider_identifier_present_check"
    t.check_constraint "enrollment_status::text = ANY (ARRAY['enrolled'::character varying, 'pending'::character varying, 'denied'::character varying, 'terminated'::character varying]::text[])", name: "corvid_provider_credentials_enrollment_status_check"
    t.check_constraint "expires_on >= effective_on", name: "corvid_provider_credentials_window_check"
    t.check_constraint "isfinite(effective_on) AND isfinite(expires_on) AND isfinite(as_of_on) AND (npi_verified_on IS NULL OR isfinite(npi_verified_on))", name: "corvid_provider_credentials_dates_finite_check"
    t.check_constraint "npi::text ~ '^[0-9]{10}$'::text", name: "corvid_provider_credentials_npi_format_check"
    t.check_constraint "npi_verified_on IS NULL OR npi_verified_on >= '2000-01-01'::date AND npi_verified_on <= as_of_on", name: "corvid_provider_credentials_npi_verified_on_range_check"
  end

  create_table "corvid_referral_contact_attempts", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "prc_referral_id", null: false
    t.datetime "attempted_at", null: false
    t.string "channel", null: false
    t.string "outcome", null: false
    t.date "appointment_on"
    t.string "confirmed_by_identifier", null: false
    t.bigint "corrects_attempt_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["corrects_attempt_id"], name: "index_corvid_referral_contact_attempts_on_corrects_attempt_id", unique: true
    t.index ["prc_referral_id", "attempted_at"], name: "idx_corvid_contact_attempts_referral_attempted_at"
    t.index ["prc_referral_id"], name: "index_corvid_referral_contact_attempts_on_prc_referral_id"
    t.index ["tenant_identifier", "prc_referral_id"], name: "idx_corvid_contact_attempts_tenant_referral"
    t.check_constraint "btrim(confirmed_by_identifier::text) <> ''::text", name: "corvid_contact_attempts_confirmed_by_present_check"
    t.check_constraint "channel::text = ANY (ARRAY['phone'::character varying, 'text'::character varying, 'mail'::character varying, 'in_person'::character varying, 'outreach_app'::character varying, 'portal'::character varying]::text[])", name: "corvid_contact_attempts_channel_check"
    t.check_constraint "outcome::text = ANY (ARRAY['reached'::character varying, 'reached_declined'::character varying, 'not_reached'::character varying, 'wrong_number'::character varying]::text[])", name: "corvid_contact_attempts_outcome_check"
  end

  create_table "corvid_referral_follow_up_requests", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier", null: false
    t.bigint "prc_referral_id", null: false
    t.string "requesting_provider_identifier", null: false
    t.string "entered_by_identifier", null: false
    t.string "source", null: false
    t.string "urgency", null: false
    t.string "service_codes_token", null: false
    t.string "diagnosis_codes_token", null: false
    t.datetime "submitted_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["prc_referral_id"], name: "index_corvid_referral_follow_up_requests_on_prc_referral_id"
    t.index ["tenant_identifier", "prc_referral_id"], name: "idx_corvid_follow_up_requests_tenant_referral"
    t.check_constraint "btrim(diagnosis_codes_token::text) <> ''::text", name: "corvid_follow_up_requests_diagnosis_codes_token_present_check"
    t.check_constraint "diagnosis_codes_token::text ~ '^[a-z]{2,4}_[A-Za-z0-9-]{1,128}$'::text", name: "corvid_follow_up_requests_diagnosis_codes_token_shape_check"
    t.check_constraint "btrim(entered_by_identifier::text) <> ''::text", name: "corvid_follow_up_requests_entered_by_present_check"
    t.check_constraint "entered_by_identifier::text ~ '^[A-Za-z0-9._-]{1,64}$'::text", name: "corvid_follow_up_requests_entered_by_shape_check"
    t.check_constraint "facility_identifier::text ~ '^[A-Za-z0-9._-]{1,64}$'::text", name: "corvid_follow_up_requests_facility_shape_check"
    t.check_constraint "btrim(requesting_provider_identifier::text) <> ''::text", name: "corvid_follow_up_requests_provider_present_check"
    t.check_constraint "requesting_provider_identifier::text ~ '^[A-Za-z0-9._-]{1,64}$'::text", name: "corvid_follow_up_requests_provider_shape_check"
    t.check_constraint "btrim(service_codes_token::text) <> ''::text", name: "corvid_follow_up_requests_service_codes_token_present_check"
    t.check_constraint "service_codes_token::text ~ '^[a-z]{2,4}_[A-Za-z0-9-]{1,128}$'::text", name: "corvid_follow_up_requests_service_codes_token_shape_check"
    t.check_constraint "source::text = 'staff_entry'::text", name: "corvid_follow_up_requests_source_check"
    t.check_constraint "tenant_identifier::text ~ '^[A-Za-z0-9._-]{1,64}$'::text", name: "corvid_follow_up_requests_tenant_shape_check"
    t.check_constraint "urgency::text = ANY (ARRAY['routine'::character varying, 'urgent'::character varying, 'asap'::character varying, 'stat'::character varying]::text[])", name: "corvid_follow_up_requests_urgency_check"
  end

  create_table "corvid_referral_follow_ups", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "prc_referral_id", null: false
    t.date "contacted_on", null: false
    t.string "channel", null: false
    t.string "outcome", null: false
    t.date "appointment_on"
    t.string "barrier_codes", default: [], null: false, array: true
    t.string "barrier_note_token"
    t.string "confirmed_by_identifier", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["prc_referral_id"], name: "index_corvid_referral_follow_ups_on_prc_referral_id"
    t.index ["tenant_identifier", "prc_referral_id"], name: "idx_corvid_referral_follow_ups_tenant_referral"
    t.check_constraint "barrier_codes <@ ARRAY['transport'::character varying, 'cost'::character varying, 'unaware'::character varying, 'other'::character varying] AND array_position(barrier_codes, NULL::character varying) IS NULL", name: "corvid_referral_follow_ups_barrier_codes_check"
    t.check_constraint "barrier_note_token IS NULL OR barrier_note_token::text ~ '^[a-z]{2,4}_[A-Za-z0-9-]{1,128}$'::text", name: "corvid_referral_follow_ups_barrier_note_token_shape_check"
    t.check_constraint "btrim(confirmed_by_identifier::text) <> ''::text", name: "corvid_referral_follow_ups_confirmed_by_present_check"
    t.check_constraint "channel::text = ANY (ARRAY['staff_call'::character varying, 'outreach_app'::character varying, 'portal'::character varying]::text[])", name: "corvid_referral_follow_ups_channel_check"
    t.check_constraint "confirmed_by_identifier::text ~ '^[A-Za-z0-9._-]{1,64}$'::text", name: "corvid_referral_follow_ups_confirmed_by_shape_check"
    t.check_constraint "facility_identifier IS NULL OR facility_identifier::text ~ '^[A-Za-z0-9._-]{1,64}$'::text", name: "corvid_referral_follow_ups_facility_shape_check"
    t.check_constraint "outcome::text = ANY (ARRAY['reached'::character varying, 'not_reached'::character varying, 'declined'::character varying]::text[])", name: "corvid_referral_follow_ups_outcome_check"
  end

  create_table "corvid_referral_fulfilment_reports", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "prc_referral_id", null: false
    t.string "source", null: false
    t.string "outcome", null: false
    t.datetime "reported_at", null: false
    t.string "detail_token"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["prc_referral_id", "reported_at"], name: "idx_corvid_fulfilment_reports_referral_reported_at"
    t.index ["prc_referral_id"], name: "index_corvid_referral_fulfilment_reports_on_prc_referral_id"
    t.index ["tenant_identifier", "prc_referral_id"], name: "idx_corvid_fulfilment_reports_tenant_referral"
    t.check_constraint "outcome::text = ANY (ARRAY['delivered'::character varying, 'not_delivered'::character varying]::text[])", name: "corvid_fulfilment_reports_outcome_check"
    t.check_constraint "source::text = ANY (ARRAY['receiving_specialist'::character varying, 'patient'::character varying, 'staff'::character varying, 'other'::character varying]::text[])", name: "corvid_fulfilment_reports_source_check"
  end

  create_table "corvid_referral_status_syncs", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.bigint "prc_referral_id", null: false
    t.string "referral_identifier", null: false
    t.string "target_status", null: false
    t.string "chs_approval_status", null: false
    t.string "idempotency_key", null: false
    t.string "state", default: "pending", null: false
    t.integer "attempts", default: 0, null: false
    t.string "last_error_class"
    t.datetime "synced_at"
    t.datetime "dead_lettered_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["idempotency_key"], name: "idx_corvid_referral_status_syncs_idempotency_key", unique: true
    t.index ["prc_referral_id"], name: "index_corvid_referral_status_syncs_on_prc_referral_id"
    t.index ["tenant_identifier", "state"], name: "idx_corvid_referral_status_syncs_tenant_state"
    t.check_constraint "chs_approval_status::text = ANY (ARRAY['A'::character varying, 'D'::character varying, 'P'::character varying]::text[])", name: "corvid_status_syncs_chs_status_check"
    t.check_constraint "state::text = ANY (ARRAY['pending'::character varying, 'synced'::character varying, 'superseded'::character varying, 'dead_lettered'::character varying]::text[])", name: "corvid_status_syncs_state_check"
    t.check_constraint "target_status::text = ANY (ARRAY['authorized'::character varying, 'denied'::character varying, 'deferred'::character varying]::text[])", name: "corvid_status_syncs_target_status_check"
  end

  create_table "corvid_resources", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "resource_identifier", null: false
    t.string "resource_type", null: false
    t.integer "capacity", null: false
    t.integer "occupied", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_identifier", "resource_identifier"], name: "idx_corvid_resources_tenant_resource_identifier", unique: true
    t.index ["tenant_identifier", "resource_type"], name: "idx_corvid_resources_tenant_resource_type"
    t.check_constraint "resource_identifier::text ~ '[^[:space:]]'::text", name: "corvid_resources_resource_identifier_present_check"
    t.check_constraint "tenant_identifier::text ~ '[^[:space:]]'::text", name: "corvid_resources_tenant_identifier_present_check"
    t.check_constraint "capacity >= 0", name: "corvid_resources_capacity_non_negative_check"
    t.check_constraint "occupied <= capacity", name: "corvid_resources_occupied_within_capacity_check"
    t.check_constraint "occupied >= 0", name: "corvid_resources_occupied_non_negative_check"
  end

  create_table "corvid_tasks", force: :cascade do |t|
    t.string "tenant_identifier", null: false
    t.string "facility_identifier"
    t.string "taskable_type", null: false
    t.bigint "taskable_id", null: false
    t.string "description"
    t.string "notes_token"
    t.string "assignee_identifier"
    t.string "status", default: "pending", null: false
    t.string "priority", default: "routine", null: false
    t.datetime "due_at"
    t.datetime "completed_at"
    t.string "milestone_key"
    t.integer "milestone_position"
    t.boolean "required", default: false
    t.string "documentation_requirements_token"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "task_type"
    t.index ["taskable_type", "taskable_id", "milestone_key"], name: "idx_corvid_tasks_taskable_milestone", unique: true, where: "(milestone_key IS NOT NULL)"
    t.index ["taskable_type", "taskable_id"], name: "index_corvid_tasks_on_taskable"
    t.index ["tenant_identifier", "assignee_identifier"], name: "idx_on_tenant_identifier_assignee_identifier_35adb7cf72"
    t.index ["tenant_identifier", "facility_identifier"], name: "idx_on_tenant_identifier_facility_identifier_aa1e96cb7e"
    t.index ["tenant_identifier", "status"], name: "index_corvid_tasks_on_tenant_identifier_and_status"
    t.index ["tenant_identifier", "task_type"], name: "index_corvid_tasks_on_tenant_identifier_and_task_type"
    t.check_constraint "priority::text = ANY (ARRAY['routine'::character varying, 'urgent'::character varying, 'asap'::character varying, 'stat'::character varying]::text[])", name: "corvid_tasks_priority_check"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying, 'in_progress'::character varying, 'completed'::character varying, 'cancelled'::character varying, 'on_hold'::character varying]::text[])", name: "corvid_tasks_status_check"
    t.check_constraint "task_type IS NULL OR (task_type::text = ANY (ARRAY['home_visit'::character varying, 'transport'::character varying, 'outreach'::character varying, 'education'::character varying]::text[]))", name: "corvid_tasks_task_type_check"
  end

  create_table "corvid_zip_cbsa_crosswalks", force: :cascade do |t|
    t.integer "fiscal_year", null: false
    t.string "zip", null: false
    t.string "cbsa", null: false
    t.string "release_label"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["fiscal_year", "zip"], name: "idx_corvid_zip_cbsa_crosswalks_fy_zip", unique: true
    t.check_constraint "cbsa::text ~ '^([0-9]{5}|[0-9]{2})$'::text", name: "corvid_zip_cbsa_crosswalks_cbsa_check"
    t.check_constraint "(fiscal_year >= 2000) AND (fiscal_year <= 2100)", name: "corvid_zip_cbsa_crosswalks_fiscal_year_check"
    t.check_constraint "zip::text ~ '^[0-9]{5}$'::text", name: "corvid_zip_cbsa_crosswalks_zip_check"
  end

  create_table "corvid_zip_localities", force: :cascade do |t|
    t.string "zip_code", null: false
    t.string "locality", null: false
    t.string "state"
    t.string "locality_name"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["locality"], name: "index_corvid_zip_localities_on_locality"
    t.index ["zip_code"], name: "index_corvid_zip_localities_on_zip_code", unique: true
  end

  add_foreign_key "corvid_alternate_resource_checks", "corvid_prc_referrals", column: "prc_referral_id"
  add_foreign_key "corvid_care_team_members", "corvid_care_teams", column: "care_team_id"
  add_foreign_key "corvid_case_outcomes", "corvid_cases", column: "case_id"
  add_foreign_key "corvid_case_programs", "corvid_cases", column: "case_id"
  add_foreign_key "corvid_cases", "corvid_care_teams", column: "care_team_id"
  add_foreign_key "corvid_claim_submissions", "corvid_prc_referrals", column: "prc_referral_id"
  add_foreign_key "corvid_committee_reviews", "corvid_prc_referrals", column: "prc_referral_id"
  add_foreign_key "corvid_community_referral_transitions", "corvid_community_referrals", column: "community_referral_id"
  add_foreign_key "corvid_compensation_plan_components", "corvid_compensation_plans", column: ["compensation_plan_id", "tenant_identifier", "currency_iso"], primary_key: ["id", "tenant_identifier", "currency_iso"], name: "fk_corvid_compensation_plan_components_plan", on_delete: :cascade
  add_foreign_key "corvid_eligibility_checklists", "corvid_prc_referrals", column: "prc_referral_id"
  add_foreign_key "corvid_fmap_determinations", "corvid_facility_authorities", column: "facility_authority_id"
  add_foreign_key "corvid_fmap_determinations", "corvid_fmap_determinations", column: "superseded_by_id"
  add_foreign_key "corvid_fmap_determinations", "corvid_fmap_rules", column: "best_available_rule_key", primary_key: "rule_key"
  add_foreign_key "corvid_fmap_determinations", "corvid_fmap_rules", column: "rule_key", primary_key: "rule_key"
  add_foreign_key "corvid_isdeaa_cost_entries", "corvid_isdeaa_cost_entries", column: ["tenant_identifier", "cost_type", "corrects_entry_id"], primary_key: ["tenant_identifier", "cost_type", "id"], name: "fk_corvid_isdeaa_costs_same_tenant_type"
  add_foreign_key "corvid_patient_notifications", "corvid_prc_referrals", column: "prc_referral_id"
  add_foreign_key "corvid_prc_overpayment_analyses", "corvid_prc_obligations", column: "prc_obligation_id"
  add_foreign_key "corvid_prc_payments", "corvid_prc_obligations", column: "prc_obligation_id"
  add_foreign_key "corvid_prc_referrals", "corvid_cases", column: "case_id"
  add_foreign_key "corvid_referral_contact_attempts", "corvid_prc_referrals", column: "prc_referral_id"
  add_foreign_key "corvid_referral_contact_attempts", "corvid_referral_contact_attempts", column: "corrects_attempt_id"
  add_foreign_key "corvid_referral_follow_up_requests", "corvid_prc_referrals", column: "prc_referral_id"
  add_foreign_key "corvid_referral_follow_ups", "corvid_prc_referrals", column: "prc_referral_id"
  add_foreign_key "corvid_referral_fulfilment_reports", "corvid_prc_referrals", column: "prc_referral_id"
  add_foreign_key "corvid_referral_status_syncs", "corvid_prc_referrals", column: "prc_referral_id"

  create_function :corvid_compensation_refuse_update, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.corvid_compensation_refuse_update()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        RAISE EXCEPTION 'UPDATE violates append-only compensation plan rows';
      END;
      $function$
  SQL

  create_function :corvid_compensation_plans_set_created_at, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.corvid_compensation_plans_set_created_at()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        NEW.created_at := (now() AT TIME ZONE 'UTC');
        RETURN NEW;
      END;
      $function$
  SQL

  create_function :corvid_compensation_plans_refuse_delete, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.corvid_compensation_plans_refuse_delete()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF OLD.effective_on <= ((clock_timestamp() AT TIME ZONE 'UTC') + interval '14 hours')::date THEN
          RAISE EXCEPTION 'DELETE violates compensation plan lock once effective';
        END IF;
        RETURN OLD;
      END;
      $function$
  SQL

  create_function :corvid_compensation_components_require_txn, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.corvid_compensation_components_require_txn()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      DECLARE
        plan_created timestamp;
      BEGIN
        SELECT created_at INTO plan_created
        FROM corvid_compensation_plans
        WHERE id = NEW.compensation_plan_id;
        IF plan_created IS DISTINCT FROM (now() AT TIME ZONE 'UTC') THEN
          RAISE EXCEPTION 'INSERT violates compensation plan create transaction';
        END IF;
        RETURN NEW;
      END;
      $function$
  SQL

  create_function :corvid_compensation_components_refuse_delete, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.corvid_compensation_components_refuse_delete()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF EXISTS (
          SELECT 1 FROM corvid_compensation_plans WHERE id = OLD.compensation_plan_id
        ) THEN
          RAISE EXCEPTION 'DELETE violates compensation plan component while plan exists';
        END IF;
        RETURN OLD;
      END;
      $function$
  SQL

  create_function :corvid_compensation_plans_require_component, sql_definition: <<-'SQL'
      CREATE OR REPLACE FUNCTION public.corvid_compensation_plans_require_component()
       RETURNS trigger
       LANGUAGE plpgsql
      AS $function$
      BEGIN
        IF EXISTS (SELECT 1 FROM corvid_compensation_plans WHERE id = NEW.id)
           AND NOT EXISTS (
             SELECT 1 FROM corvid_compensation_plan_components
             WHERE compensation_plan_id = NEW.id
           ) THEN
          RAISE EXCEPTION 'INSERT violates compensation plan requires a component';
        END IF;
        RETURN NULL;
      END;
      $function$
  SQL

  create_trigger :corvid_compensation_components_refuse_update, sql_definition: <<-SQL
      CREATE TRIGGER corvid_compensation_components_refuse_update BEFORE UPDATE ON public.corvid_compensation_plan_components FOR EACH ROW EXECUTE FUNCTION corvid_compensation_refuse_update()
  SQL

  create_trigger :corvid_compensation_components_require_txn, sql_definition: <<-SQL
      CREATE TRIGGER corvid_compensation_components_require_txn BEFORE INSERT ON public.corvid_compensation_plan_components FOR EACH ROW EXECUTE FUNCTION corvid_compensation_components_require_txn()
  SQL

  create_trigger :corvid_compensation_components_refuse_delete, sql_definition: <<-SQL
      CREATE TRIGGER corvid_compensation_components_refuse_delete BEFORE DELETE ON public.corvid_compensation_plan_components FOR EACH ROW EXECUTE FUNCTION corvid_compensation_components_refuse_delete()
  SQL

  create_trigger :corvid_compensation_plans_refuse_delete, sql_definition: <<-SQL
      CREATE TRIGGER corvid_compensation_plans_refuse_delete BEFORE DELETE ON public.corvid_compensation_plans FOR EACH ROW EXECUTE FUNCTION corvid_compensation_plans_refuse_delete()
  SQL

  create_trigger :corvid_compensation_plans_set_created_at, sql_definition: <<-SQL
      CREATE TRIGGER corvid_compensation_plans_set_created_at BEFORE INSERT ON public.corvid_compensation_plans FOR EACH ROW EXECUTE FUNCTION corvid_compensation_plans_set_created_at()
  SQL

  create_trigger :corvid_compensation_plans_refuse_update, sql_definition: <<-SQL
      CREATE TRIGGER corvid_compensation_plans_refuse_update BEFORE UPDATE ON public.corvid_compensation_plans FOR EACH ROW EXECUTE FUNCTION corvid_compensation_refuse_update()
  SQL

  create_trigger :corvid_compensation_plans_require_component, sql_definition: <<-SQL
      CREATE CONSTRAINT TRIGGER corvid_compensation_plans_require_component AFTER INSERT ON public.corvid_compensation_plans DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION corvid_compensation_plans_require_component()
  SQL
end
