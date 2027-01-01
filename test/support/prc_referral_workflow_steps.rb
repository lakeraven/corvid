# frozen_string_literal: true

# Shared PRC referral lifecycle steps for tests that need a referral at a given
# point in the workflow. Per-file differences (identifier prefix, approver
# identifier, created-row tracking) are keyword arguments; a test class that
# needs fixed values defines a one-line private wrapper that calls `super`.
#
# Helpers whose behaviour differs between files (extra transitions, different
# fixtures) stay in the test file that owns them.
#
# Constants PATIENT and FACILITY are read from the including test class.
# Requires the global `exhaust_alternate_resources!` helper from test_helper.
module PrcReferralWorkflowSteps
  private

  # Creates a draft referral on a new case. `track`, when given, receives the
  # new referral id so a teardown can delete the rows it created.
  def draft_referral!(prefix:, hex: 4, track: nil)
    kase = Corvid::Case.create!(patient_identifier: self.class::PATIENT, facility_identifier: self.class::FACILITY)
    referral = Corvid::PrcReferral.create!(
      case: kase,
      referral_identifier: "#{prefix}#{SecureRandom.hex(hex)}",
      facility_identifier: self.class::FACILITY
    )
    track << referral.id if track
    referral
  end

  # Needs a `draft_referral!` with no required arguments in the including class.
  def referral_in_eligibility_review!
    referral = draft_referral!
    referral.submit!
    referral.begin_eligibility_review!
    referral.reload
  end

  def complete_checklist_only!(referral)
    checklist = referral.eligibility_checklist
    Corvid::EligibilityChecklist::NON_APPROVAL_ITEMS.each do |item|
      fields = Corvid::EligibilityChecklist::ITEM_FIELDS.fetch(item)
      kwargs = {}
      kwargs[:source] = "test_fixture" if fields.key?(:source)
      kwargs[:by] = "usr_submitter" if fields.key?(:by)
      checklist.verify_item!(item, **kwargs)
    end
    referral.reload
  end

  def complete_checklist_and_management!(referral, approver:)
    complete_checklist_only!(referral)
    referral.request_management_approval!
    referral.pending_approval_by = approver
    referral.approve_management!
  end

  # Takes a referral through committee review with a current exhaustion stamp.
  # Needs a no-argument `complete_checklist_and_management!(referral)` wrapper.
  def referral_ready_to_authorize!
    referral = referral_in_eligibility_review!
    complete_checklist_and_management!(referral)
    exhaust_alternate_resources!(referral)
    referral.verify_alternate_resources!
    referral.update!(medical_priority: 3, estimated_cost: 75_000)
    record_priority_review!(referral)
    referral.complete_priority_assignment!
    assert referral.committee_review?, "expected committee_review before authorize"
    exhaust_alternate_resources!(referral, date_of_service: Date.current, as_of: Time.current)
    referral.reload
  end

  # Drives a submitted referral all the way to authorization.
  def authorize_referral!(referral, approver: "usr_other")
    referral.submit!
    referral.begin_eligibility_review!
    complete_checklist_only!(referral)
    referral.request_management_approval!
    referral.pending_approval_by = approver
    referral.approve_management!
    exhaust_alternate_resources!(referral)
    referral.verify_alternate_resources!
    referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
    record_priority_review!(referral)
    referral.complete_priority_assignment!
    referral.authorize! if referral.may_authorize?
    referral.reload
  end

  # Verifies the non-approval checklist items, creating the checklist when absent.
  def complete_non_approval_checklist!(referral, clerk:)
    checklist = referral.eligibility_checklist || referral.create_eligibility_checklist!(
      tenant_identifier: referral.tenant_identifier,
      facility_identifier: referral.facility_identifier
    )

    checklist.verify_item!(:application_complete, by: clerk)
    checklist.verify_item!(:identity_verified, source: "manual")
    checklist.verify_item!(:insurance_verified, source: "manual")
    checklist.verify_item!(:residency_verified, source: "manual")
    checklist.verify_item!(:enrollment_verified, source: "manual")
    checklist.verify_item!(:clinical_necessity_documented, source: "manual")
  end

  def create_referral_record(prefix: "rf_", **attrs)
    kase = Corvid::Case.create!(patient_identifier: self.class::PATIENT, facility_identifier: self.class::FACILITY)
    Corvid::PrcReferral.create!(
      {
        case: kase,
        referral_identifier: "#{prefix}#{SecureRandom.hex(4)}",
        facility_identifier: self.class::FACILITY,
        estimated_cost: 5_000
      }.merge(attrs)
    )
  end

  # Seeds the in-memory adapter with a pending record for the referral. A nil
  # `estimated_cost` falls back to the referral's own cost, then 5_000.
  def seed_adapter(referral, patient: nil, estimated_cost: nil)
    Corvid.adapter.add_referral(
      referral.referral_identifier,
      patient_identifier: patient || self.class::PATIENT,
      status: "pending",
      estimated_cost: estimated_cost || referral.estimated_cost || 5_000,
      emergent: false,
      urgent: false,
      chs_approval_status: "P",
      service_requested: "TEST"
    )
  end
end
