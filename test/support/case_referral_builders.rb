# frozen_string_literal: true

# Shared record builders for tests that need a case and a PRC referral.
#
# Each test file keeps its own helper name and its own values (patient
# identifier, facility, identifier prefix, estimated cost); a one-line private
# wrapper passes them in. Optional keywords left nil are omitted from the
# create call, so a caller that never set one keeps the model default.
#
# Helpers that wrap the rows in extra setup (a tenant block, a different
# object type) stay in the test file that owns them.
module CaseReferralBuilders
  private

  def create_case_record(patient_identifier:, facility_identifier: nil, lifecycle_status: nil)
    attrs = { patient_identifier: patient_identifier }
    attrs[:lifecycle_status] = lifecycle_status if lifecycle_status
    attrs[:facility_identifier] = facility_identifier if facility_identifier
    Corvid::Case.create!(**attrs)
  end

  # `referral_identifier` is used as given; build it with the caller's prefix.
  # Extra keywords (tenant_identifier, estimated_cost_cents, ...) pass through.
  def create_referral_record(kase:, referral_identifier:, facility_identifier: nil, **attrs)
    attrs[:facility_identifier] = facility_identifier if facility_identifier
    Corvid::PrcReferral.create!(case: kase, referral_identifier: referral_identifier, **attrs)
  end
end
