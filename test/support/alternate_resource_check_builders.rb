# frozen_string_literal: true

# Shared record builders for tests that need alternate-resource checks.
#
# The set builders take the referral they populate. A file that needs its own
# Medicaid check keeps the name `create_medicaid_check!`; a one-line private
# wrapper passes in its referral and starting status.
#
# Builders that behave differently (for example, ones that set `checked_at`)
# stay in the test file that owns them.
module AlternateResourceCheckBuilders
  private

  # Creates one new row per resource type.
  def create_all_twelve_unavailable_checks(referral, status_overrides = {})
    Corvid::AlternateResourceCheck::RESOURCE_TYPES.each do |type|
      status = status_overrides.fetch(type, "not_enrolled")
      check = Corvid::AlternateResourceCheck.create!(
        prc_referral: referral,
        resource_type: type,
        status: status
      )
      # Issue #668: exhaustion defaults to Date.current and requires current checks.
      stamp_alternate_resource_check_current!(check) unless %w[not_checked checking].include?(status)
    end
  end

  # Updates the referral's existing rows, creating any that are missing.
  def create_all_determined_checks(referral, status_overrides = {})
    Corvid::AlternateResourceCheck::RESOURCE_TYPES.each do |type|
      check = referral.alternate_resource_checks.find_or_initialize_by(resource_type: type)
      check.status = status_overrides.fetch(type, "not_enrolled")
      check.save!
      # Issue #668: authorization gates require current determinations, not any-age rows.
      stamp_alternate_resource_check_current!(check) unless check.not_checked? || check.checking?
    end
    referral.alternate_resource_checks.reload
  end

  def create_medicaid_check!(prc_referral:, status:)
    Corvid::AlternateResourceCheck.create!(
      prc_referral: prc_referral,
      resource_type: "medicaid",
      status: status
    )
  end
end
