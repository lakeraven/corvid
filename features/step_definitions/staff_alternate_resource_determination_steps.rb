# frozen_string_literal: true

NON_MEDICAID_TYPES = (Corvid::AlternateResourceCheck::RESOURCE_TYPES - %w[medicaid]).freeze

Given("the Medicaid alternate resource check exists with status {string}") do |status|
  @check = @medicaid_check = @referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
  @check.update!(status: status) if @check.status != status
  @check.reload
end

Given("the eleven non-Medicaid alternate resource checks are current and unavailable") do
  NON_MEDICAID_TYPES.each do |type|
    check = @referral.alternate_resource_checks.find_or_create_by!(resource_type: type) do |row|
      row.status = "not_enrolled"
    end
    check.update!(status: "not_enrolled")
    stamp_alternate_resource_check_current!(check)
  end
  @referral.alternate_resource_checks.reload
end

Given("electronic eligibility verification for Medicaid returns no answer") do
  patient_id = @referral.case.patient_identifier
  Corvid.adapter.define_singleton_method(:verify_eligibility) do |pid, type|
    next unless pid == patient_id && type == "medicaid"

    nil
  end
end

Given(
  "staff recorded a {string} alternate resource determination for Medicaid with source {string} " \
  "and recorder {string} and payer answer date {string}"
) do |status, source, recorder, answer_date|
  @last_recorder = recorder
  @medicaid_check = @referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
  @medicaid_check.record_staff_determination!(
    status: status,
    source: source,
    recorded_by_identifier: recorder,
    determined_on: Date.iso8601(answer_date)
  )
  @medicaid_check.reload
end

Given("the Medicaid alternate resource check was stamped current for authorization") do
  @medicaid_check = @referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
  stamp_alternate_resource_check_current!(@medicaid_check)
end

When(
  "staff records a {string} alternate resource determination for Medicaid with source {string} " \
  "and recorder {string} and payer answer date {string}"
) do |status, source, recorder, answer_date|
  @last_recorder = recorder
  @medicaid_check = @referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
  @staff_determination = @medicaid_check.record_staff_determination!(
    status: status,
    source: source,
    recorded_by_identifier: recorder,
    determined_on: Date.iso8601(answer_date)
  )
  @check = @medicaid_check = @medicaid_check.reload
end

When(
  "staff attempt to record a {string} alternate resource determination for Medicaid without a source " \
  "and recorder {string} and payer answer date {string}"
) do |status, recorder, answer_date|
  @last_recorder = recorder
  @medicaid_check = @referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
  @staff_determination_error = nil
  begin
    @medicaid_check.record_staff_determination!(
      status: status,
      source: nil,
      recorded_by_identifier: recorder,
      determined_on: Date.iso8601(answer_date)
    )
  rescue StandardError => e
    @staff_determination_error = e
  end
  @medicaid_check.reload
end

When(
  "staff attempt to record a {string} alternate resource determination for Medicaid with source {string} " \
  "without a recorder and payer answer date {string}"
) do |status, source, answer_date|
  @medicaid_check = @referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
  @staff_determination_error = nil
  begin
    @medicaid_check.record_staff_determination!(
      status: status,
      source: source,
      recorded_by_identifier: nil,
      determined_on: Date.iso8601(answer_date)
    )
  rescue StandardError => e
    @staff_determination_error = e
  end
  @medicaid_check.reload
end

When(
  "staff attempt to record a {string} alternate resource determination for Medicaid with source {string} " \
  "and recorder {string} and payer answer date {string}"
) do |status, source, recorder, answer_date|
  @last_recorder = recorder
  @medicaid_check = @referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
  @staff_determination_error = nil
  begin
    @medicaid_check.record_staff_determination!(
      status: status,
      source: source,
      recorded_by_identifier: recorder,
      determined_on: Date.iso8601(answer_date)
    )
  rescue StandardError => e
    @staff_determination_error = e
  end
  @medicaid_check.reload
end

Then("alternate resources for the referral should be exhausted") do
  assert @referral.alternate_resources_exhausted?,
    "expected alternate_resources_exhausted? to be true"
  assert Corvid::AlternateResourceCheck.all_exhausted?(@referral),
    "expected AlternateResourceCheck.all_exhausted? to be true"
end

Then("alternate resources for the referral should not be exhausted") do
  refute @referral.alternate_resources_exhausted?,
    "expected alternate_resources_exhausted? to be false"
  refute Corvid::AlternateResourceCheck.all_exhausted?(@referral),
    "expected AlternateResourceCheck.all_exhausted? to be false"
end

Then("authorization blockers must not mention determination source or recorder") do
  blockers = @referral.authorization_blockers
  Corvid::AlternateResourceDetermination::SOURCES.each do |source|
    blockers.each do |line|
      refute_includes line, source, "authorization_blockers must not include source #{source.inspect}"
    end
  end
  if @last_recorder.present?
    blockers.each do |line|
      refute_includes line, @last_recorder, "authorization_blockers must not include recorder identifier"
    end
  end
end

Then("staff alternate resource determination recording should be refused") do
  assert @staff_determination_error.is_a?(ActiveRecord::RecordInvalid),
    "expected RecordInvalid, got #{@staff_determination_error.class}: #{@staff_determination_error}"
end

Then("staff alternate resource determination recording should be refused with ArgumentError") do
  assert @staff_determination_error.is_a?(ArgumentError),
    "expected ArgumentError, got #{@staff_determination_error.class}: #{@staff_determination_error}"
end

Then("no staff alternate resource determination should be saved") do
  assert_equal 0, Corvid::AlternateResourceDetermination.count,
    "expected no determination rows"
end

Then("one staff alternate resource determination row should exist for Medicaid") do
  check = @referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
  assert_equal 1, check.staff_determinations.count
end
