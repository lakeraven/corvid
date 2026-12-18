# frozen_string_literal: true

# CHR program templates (part of #105). Reuses the shared tenant, registry
# and case-creation steps; only CHR-specific steps live here.

Then("the CHR template codes should be exactly {string}") do |comma_list|
  expected = comma_list.split(",").map(&:strip).sort
  codes = Corvid::ProgramRegistry::CHR_TEMPLATE_CODES
  assert codes.frozen?, "expected CHR_TEMPLATE_CODES to be frozen"
  assert_equal expected, codes.map(&:to_s).sort
end

Then("the case milestones should match the {string} template anchored on {string}") do |code, anchor|
  anchor_date = Date.parse(anchor)
  template = Corvid::ProgramRegistry.find(code)
  refute_nil template, "expected template #{code} to be registered"
  refute_empty template.milestones, "expected template #{code} to carry milestones"

  tasks = @case.tasks.order(:milestone_position).to_a
  assert_equal template.milestones.map { |m| m[:key] }, tasks.map(&:milestone_key)
  template.milestones.zip(tasks).each do |m, task|
    assert_equal anchor_date + m[:days_after_anchor], task.due_at.to_date, m[:key]
    assert_equal m[:required], task.required, m[:key]
    assert_equal @case.tenant_identifier, task.tenant_identifier
  end
  enrollment = @case.case_programs.sole
  assert_equal code, enrollment.program_code
  assert_equal anchor_date, enrollment.enrollment_date
end

When("I try to create a case for patient {string} from template {string}") do |patient, code|
  @template_error = nil
  begin
    Corvid::ProgramTemplateService.create_case(
      program_type: code,
      patient_identifier: patient,
      facility_identifier: @facility,
      anchor_date: Date.current
    )
  rescue Corvid::ProgramTemplateService::UnknownTemplateError => e
    @template_error = e
  end
  @attempted_template = code
end

Then("the template should be rejected as could not determine") do
  refute_nil @template_error, "expected UnknownTemplateError for #{@attempted_template.inspect}"
  assert_kind_of ArgumentError, @template_error
  assert_match(/could not determine/i, @template_error.message)
  assert_includes @template_error.message, @attempted_template
end

Then("no case should exist for patient {string}") do |patient|
  assert_equal 0, Corvid::Case.unscoped.where(patient_identifier: patient).count
  assert_equal 0, Corvid::CaseProgram.unscoped.where(program_code: @attempted_template).count
end

When("I look up CHR template {string}") do |code|
  @chr_lookup = Corvid::ProgramTemplateService.chr_template(code)
end

Then("the CHR template lookup should answer {string} with reason {string}") do |status, reason|
  assert_equal status.to_sym, @chr_lookup.status
  refute @chr_lookup.found?
  assert_nil @chr_lookup.entry
  assert_equal reason.to_sym, @chr_lookup.reason
end
