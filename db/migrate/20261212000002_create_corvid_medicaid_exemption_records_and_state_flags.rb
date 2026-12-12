# frozen_string_literal: true

# corvid#420: staff-recorded Medicaid Indian exemption status, and state
# work-reporting / six-month renewal flags. A row states what staff recorded
# from a document. It is not the 42 CFR 447.51 determination (#622).
class CreateCorvidMedicaidExemptionRecordsAndStateFlags < ActiveRecord::Migration[8.1]
  # Same lists as Corvid::MedicaidExemptionRecord and Corvid::MedicaidStateFlag.
  STATUSES = %w[exempt not_exempt unknown].freeze
  BASES = %w[
    tribal_enrollment_document ihs_eligibility_record state_medicaid_record other_documentary_evidence
  ].freeze
  FLAG_TYPES = %w[work_reporting six_month_renewal].freeze

  # Unicode White_Space: the set Ruby /[[:space:]]/ and String#blank? treat as
  # blank. Postgres ARE escapes, in a single-quoted Ruby string so the
  # backslashes reach SQL. [[:space:]] is not used. On this server's C.UTF-8
  # locale it does not match U+00A0 or U+0085. The span U+2000 through U+200A
  # (en quad through hair space) is one code-point range and contains nothing
  # else. \t \n \v (U+000B) \f \r space, U+0085, U+00A0, U+1680, that span,
  # U+2028, U+2029, U+202F, U+205F, U+3000.
  UNICODE_WHITESPACE =
    '\t\n\v\f\r \u0085\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000'
  # At least one ASCII letter or digit. A token of only White_Space, invisible
  # format characters (U+200B, U+FEFF, U+00AD), or punctuation cites nothing.
  # An explicit ASCII range does not depend on the server's locale, as
  # [[:alnum:]] and [[:graph:]] do. Same rule as
  # Corvid::MedicaidExemptionRecord::EVIDENCE_TOKEN_FORMAT.
  EVIDENCE_TOKEN_CHECK = "evidence_token ~ '[A-Za-z0-9]'"
  # Stored person tokens neither start nor end with Unicode whitespace, which
  # also makes them non-empty and not whitespace-only. \A and \Z are the
  # start and end of the string, so an interior newline is not an edge. The
  # model strips on write; this refuses a raw insert that skips that. btrim is
  # not used: it removes only U+0020.
  PERSON_IDENTIFIER_CHECK = [
    "person_identifier ~ '\\A[^#{UNICODE_WHITESPACE}]'",
    "person_identifier ~ '[^#{UNICODE_WHITESPACE}]\\Z'"
  ].join(" AND ")
  # recorded_at is a real moment. Infinity is not a time, and a value before
  # 2000-01-01 is a mistyped date, not a status that was recorded.
  RECORDED_AT_CHECK = "isfinite(recorded_at) AND recorded_at >= '2000-01-01'"

  def change
    create_exemption_records_table
    add_exemption_record_indexes
    add_exemption_record_checks
    create_state_flags_table
    add_state_flag_indexes
    add_state_flag_checks
  end

  private

  def create_exemption_records_table
    create_table :corvid_medicaid_exemption_records do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :person_identifier, null: false
      t.string :status, null: false
      t.string :basis, null: false
      t.string :evidence_token, null: false
      t.string :recorded_by_identifier, null: false
      t.datetime :recorded_at, null: false
      t.timestamps
    end
  end

  def add_exemption_record_indexes
    add_index :corvid_medicaid_exemption_records,
              [ :tenant_identifier, :person_identifier, :recorded_at, :id ],
              name: "idx_corvid_medicaid_exemption_records_current"
  end

  def create_state_flags_table
    create_table :corvid_medicaid_state_flags do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :person_identifier, null: false
      t.string :flag_type, null: false
      t.date :flagged_on, null: false
      t.string :source_token
      t.string :recorded_by_identifier, null: false
      t.datetime :cleared_at
      t.timestamps
    end
  end

  def add_state_flag_indexes
    add_index :corvid_medicaid_state_flags,
              [ :tenant_identifier, :person_identifier ],
              name: "idx_corvid_medicaid_state_flags_tenant_person"
    add_index :corvid_medicaid_state_flags,
              [ :tenant_identifier, :person_identifier, :flagged_on ],
              where: "cleared_at IS NULL",
              name: "idx_corvid_medicaid_state_flags_open"
  end

  def add_exemption_record_checks
    add_check_constraint :corvid_medicaid_exemption_records,
                         in_list("status", STATUSES),
                         name: "corvid_medicaid_exemption_records_status_check"
    add_check_constraint :corvid_medicaid_exemption_records,
                         in_list("basis", BASES),
                         name: "corvid_medicaid_exemption_records_basis_check"
    add_check_constraint :corvid_medicaid_exemption_records,
                         EVIDENCE_TOKEN_CHECK,
                         name: "corvid_medicaid_exemption_records_evidence_token_check"
    add_check_constraint :corvid_medicaid_exemption_records,
                         PERSON_IDENTIFIER_CHECK,
                         name: "corvid_medicaid_exemption_records_person_identifier_check"
    add_check_constraint :corvid_medicaid_exemption_records,
                         RECORDED_AT_CHECK,
                         name: "corvid_medicaid_exemption_records_recorded_at_check"
  end

  def add_state_flag_checks
    add_check_constraint :corvid_medicaid_state_flags,
                         in_list("flag_type", FLAG_TYPES),
                         name: "corvid_medicaid_state_flags_flag_type_check"
    add_check_constraint :corvid_medicaid_state_flags,
                         PERSON_IDENTIFIER_CHECK,
                         name: "corvid_medicaid_state_flags_person_identifier_check"
  end

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end
end
