# frozen_string_literal: true

# Records a synthetic medical-priority review so existing authorization
# scenarios can still complete. Does not change scenario assertions.
def record_priority_review!(referral)
  priority = referral.medical_priority
  priority = 2 unless priority.is_a?(Integer) && priority.between?(1, 3)
  Corvid::MedicalPriorityService.review(
    referral,
    priority: priority,
    reviewer: "usr_priority_reviewer",
    rationale: "SYNTHETIC_TEST_PRIORITY_REVIEW_RATIONALE"
  )
end
