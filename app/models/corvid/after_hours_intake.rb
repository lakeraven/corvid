# frozen_string_literal: true

module Corvid
  # One after-hours intake: the structured voicemail a caller leaves outside
  # clinic hours (corvid#329). No raw PHI is held at rest. The patient name,
  # date of birth, vendor, callback number and nature of the emergency are
  # stored only as vault tokens (ADR 0003); the row itself carries opaque
  # identifiers, when the message was received and the date of service.
  #
  # Nothing is defaulted. The database has NOT NULL on every column but
  # facility_identifier, and check constraints refusing an
  # intake_identifier or token that is empty after btrim (which strips
  # spaces only). This model's presence validations (blank?) also refuse
  # other whitespace in those columns, a nil received_at or service_date,
  # and a blank tenant_identifier (TenantScoped), which the database would
  # accept. Corvid::AfterHoursIntakeService validates the caller's fields
  # and writes the tokens; this model does not see the raw values.
  class AfterHoursIntake < Corvid::ApplicationRecord
    self.table_name = "corvid_after_hours_intakes"

    include TenantScoped

    TOKEN_COLUMNS = %i[
      patient_name_token date_of_birth_token vendor_token callback_number_token emergency_nature_token
    ].freeze

    # presence uses blank?, so a string of only whitespace is refused too,
    # not just one of spaces as the btrim check constraints catch.
    validates :intake_identifier, presence: true
    validates :received_at, presence: true
    validates :service_date, presence: true
    validates(*TOKEN_COLUMNS, presence: true)
  end
end
