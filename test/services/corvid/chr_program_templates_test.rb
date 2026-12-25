# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# Issue: CHR (Community Health Representative) programs start from program
# templates. Part of #105. Synthetic identifiers only.
class Corvid::ChrProgramTemplatesTest < ActiveSupport::TestCase
  TENANT = "tnt_chr_test"
  FACILITY = "fac_chr_a"
  ANCHOR = Date.new(2026, 3, 2)
  CHR_CODES = %w[chr_diabetes_prevention chr_elder_care chr_maternal_health].freeze

  setup do
    Corvid::ProgramRegistry.reset!
  end

  teardown do
    Corvid::ProgramRegistry.reset!
  end

  # -- 1. Built-in CHR templates ---------------------------------------------

  test "CHR_TEMPLATE_CODES is a frozen array of exactly the three CHR codes" do
    codes = Corvid::ProgramRegistry::CHR_TEMPLATE_CODES
    assert_kind_of Array, codes
    assert codes.frozen?, "expected CHR_TEMPLATE_CODES to be frozen"
    assert_equal CHR_CODES.sort, codes.map(&:to_s).sort
    assert_equal 3, codes.size
  end

  test "each CHR template is registered after reset! with a well-formed milestone ladder" do
    CHR_CODES.each do |code|
      entry = Corvid::ProgramRegistry.find(code)
      refute_nil entry, "expected built-in CHR template #{code}"
      assert_equal code, entry.code
      assert entry.display_name.to_s.strip.present?, "#{code} needs a display name"

      ladder = entry.milestones
      refute_empty ladder, "#{code} must have a non-empty milestone ladder"
      ladder.each do |m|
        assert m[:key].to_s.strip.present?, "#{code} milestone key blank: #{m.inspect}"
        assert m[:description].to_s.strip.present?, "#{code} milestone description blank: #{m.inspect}"
        assert_kind_of Integer, m[:days_after_anchor]
        assert_operator m[:days_after_anchor], :>=, 0
        assert_includes [ true, false ], m[:required]
      end

      keys = ladder.map { |m| m[:key] }
      assert_equal keys.uniq, keys, "#{code} milestone keys must be unique"
      assert ladder.any? { |m| m[:required] }, "#{code} needs at least one required milestone"
      days = ladder.map { |m| m[:days_after_anchor] }
      assert_equal days.sort, days, "#{code} ladder must be sorted by days_after_anchor"
      assert_equal 0, ladder.first[:days_after_anchor], "#{code} first milestone must be at day 0"
    end
  end

  test "existing built-in programs remain registered and unchanged" do
    %w[tb hep_b immunization sti neonatal lead communicable_disease].each do |code|
      assert Corvid::ProgramRegistry.exists?(code), "expected built-in #{code} to remain"
    end
    assert_equal %w[initial_skin_test chest_xray treatment_start followup_6mo],
      Corvid::ProgramRegistry.find("tb").milestones.map { |m| m[:key] }
    assert_equal 270,
      Corvid::ProgramRegistry.find("hep_b").milestones.find { |m| m[:key] == "post_vaccination_test" }[:days_after_anchor]
    %w[sti neonatal lead communicable_disease].each do |code|
      assert_equal [], Corvid::ProgramRegistry.find(code).milestones
    end
  end

  # -- 2. Fail-closed template lookup ----------------------------------------

  test "chr_template finds each CHR template by String code" do
    CHR_CODES.each do |code|
      result = Corvid::ProgramTemplateService.chr_template(code)
      assert_equal :found, result.status, code
      assert result.found?, code
      refute_nil result.entry, code
      assert_equal code, result.entry.code
      assert_nil result.reason
    end
  end

  test "chr_template accepts a Symbol code" do
    result = Corvid::ProgramTemplateService.chr_template(:chr_elder_care)
    assert_equal :found, result.status
    assert result.found?
    assert_equal "chr_elder_care", result.entry.code
    assert_nil result.reason
  end

  test "chr_template answers determined_no for a registered non-CHR program" do
    result = Corvid::ProgramTemplateService.chr_template("tb")
    assert_equal :determined_no, result.status
    refute result.found?
    assert_nil result.entry
    assert_equal :not_a_chr_template, result.reason
  end

  test "chr_template answers could_not_determine for an unknown code" do
    result = Corvid::ProgramTemplateService.chr_template("chr_not_a_template")
    assert_equal :could_not_determine, result.status
    refute result.found?
    assert_nil result.entry
    assert_equal :unknown_template, result.reason
  end

  test "chr_template answers could_not_determine for nil, empty and whitespace names" do
    [ nil, "", "   " ].each do |name|
      result = Corvid::ProgramTemplateService.chr_template(name)
      assert_equal :could_not_determine, result.status, name.inspect
      refute result.found?, name.inspect
      assert_nil result.entry, name.inspect
      assert_equal :blank_template, result.reason, name.inspect
    end
  end

  test "chr_template fails closed when the registry has been cleared" do
    Corvid::ProgramRegistry.clear!
    CHR_CODES.each do |code|
      result = Corvid::ProgramTemplateService.chr_template(code)
      assert_equal :could_not_determine, result.status, code
      refute result.found?, code
      assert_nil result.entry, code
      assert_equal :unknown_template, result.reason, code
    end
  ensure
    Corvid::ProgramRegistry.reset!
  end

  # -- 3. Seeding a new program from a template ------------------------------

  test "create_case seeds a new intake case from each CHR template" do
    CHR_CODES.each_with_index do |code, i|
      with_tenant(TENANT) do
        template = Corvid::ProgramRegistry.find(code)
        refute_nil template, "expected CHR template #{code} to be registered"

        kase = Corvid::ProgramTemplateService.create_case(
          program_type: code,
          patient_identifier: "pt_chr_00#{i + 1}",
          facility_identifier: FACILITY,
          anchor_date: ANCHOR
        )

        assert kase.persisted?
        assert_equal "intake", kase.lifecycle_status
        enrollment = kase.case_programs.sole
        assert_equal code, enrollment.program_code
        assert_equal ANCHOR, enrollment.enrollment_date

        tasks = kase.tasks.order(:milestone_position).to_a
        assert_equal template.milestones.size, tasks.size, code
        template.milestones.each_with_index do |m, idx|
          task = tasks[idx]
          assert_equal m[:key], task.milestone_key, "#{code} position #{idx}"
          assert_equal idx, task.milestone_position
          assert_equal ANCHOR + m[:days_after_anchor], task.due_at.to_date, "#{code} #{m[:key]}"
          assert_equal m[:required], task.required, "#{code} #{m[:key]}"
          assert_equal kase.tenant_identifier, task.tenant_identifier
        end
        assert_equal TENANT, kase.tenant_identifier
      end
    end
  end

  # -- 4. A template never changes an existing patient's programme -----------

  test "create_case from a CHR template leaves an existing patient's enrollments untouched" do
    with_tenant(TENANT) do
      prior_chr_case = Corvid::Case.create!(
        patient_identifier: "pt_chr_existing",
        facility_identifier: FACILITY,
        lifecycle_status: "intake",
        intake_at: Time.current
      )
      prior_chr = Corvid::CaseProgram.create!(
        case: prior_chr_case,
        program_code: "chr_diabetes_prevention",
        enrollment_date: Date.new(2025, 6, 15),
        enrollment_status: "inactive"
      )

      prior_tb_case = Corvid::ProgramTemplateService.create_case(
        program_type: "tb",
        patient_identifier: "pt_chr_existing",
        facility_identifier: FACILITY,
        anchor_date: Date.new(2025, 9, 1)
      )
      prior_tb = prior_tb_case.case_programs.sole

      before_programs = [ prior_chr, prior_tb ].map { |cp| cp.reload.attributes }
      before_task_counts = [ prior_chr_case, prior_tb_case ].map { |k| k.tasks.count }

      kase = Corvid::ProgramTemplateService.create_case(
        program_type: "chr_diabetes_prevention",
        patient_identifier: "pt_chr_existing",
        facility_identifier: FACILITY,
        anchor_date: ANCHOR
      )

      refute_includes [ prior_chr_case.id, prior_tb_case.id ], kase.id
      assert_equal "chr_diabetes_prevention", kase.case_programs.sole.program_code

      after_programs = [ prior_chr, prior_tb ].map { |cp| cp.reload.attributes }
      assert_equal before_programs, after_programs
      assert_equal "inactive", prior_chr.enrollment_status
      assert_equal Date.new(2025, 6, 15), prior_chr.enrollment_date
      assert_equal prior_chr_case.id, prior_chr.case_id
      assert_equal before_task_counts, [ prior_chr_case, prior_tb_case ].map { |k| k.tasks.count }
    end
  end

  # -- 5. Unknown template is rejected before any side effect ----------------

  test "UnknownTemplateError is an ArgumentError" do
    assert_operator Corvid::ProgramTemplateService::UnknownTemplateError, :<, ArgumentError
  end

  test "create_case rejects an unknown, nil or empty template before any side effect" do
    [ "chr_not_a_template", nil, "" ].each do |bad|
      store_calls = 0
      with_tenant(TENANT) do
        Corvid.adapter.stub(:store_text, ->(**) { store_calls += 1; "tok_should_not_exist" }) do
          assert_no_difference -> { Corvid::Case.unscoped.count } do
            assert_no_difference -> { Corvid::CaseProgram.unscoped.count } do
              assert_no_difference -> { Corvid::Task.unscoped.count } do
                error = assert_raises(Corvid::ProgramTemplateService::UnknownTemplateError) do
                  Corvid::ProgramTemplateService.create_case(
                    program_type: bad,
                    patient_identifier: "pt_chr_reject",
                    facility_identifier: FACILITY,
                    anchor_date: ANCHOR,
                    program_data: { note: "synthetic programme note" }
                  )
                end
                assert_match(/could not determine/i, error.message)
                assert_includes error.message, bad.to_s if bad.present?
              end
            end
          end
        end
      end
      assert_equal 0, store_calls, "store_text must not be called for program_type #{bad.inspect}"
    end
  end
end
