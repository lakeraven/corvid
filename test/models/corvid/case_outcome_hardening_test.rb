# frozen_string_literal: true

require "test_helper"

# corvid#332: failure paths beyond the spec file. SQL bind logs filter the
# outcome code and date, an explicit foreign tenant_identifier is refused, a
# foreign case object gives the same error as a missing case, and a Julian
# Date is refused for outcome_on.
class Corvid::CaseOutcomeHardeningTest < ActiveSupport::TestCase
  TENANT = "tnt_332h"
  OTHER_TENANT = "tnt_332h_other"
  FACILITY = "fac_332h"
  PROGRAM = "housing_support_332h"

  setup do
    Corvid::ProgramRegistry.register(PROGRAM, display_name: "Housing Support", outcome_codes: %w[housed lost_to_contact])
  end

  teardown do
    Corvid::ProgramRegistry.reset!
  end

  def enrolled_case(suffix)
    Corvid::Case.create!(patient_identifier: "pt_332h_#{suffix}", facility_identifier: FACILITY).tap do |kase|
      Corvid::CaseProgram.create!(case: kase, program_code: PROGRAM, facility_identifier: FACILITY,
                                  enrollment_date: Date.new(2026, 1, 5), enrollment_status: "active")
    end
  end

  def build_outcome(kase, **attrs)
    Corvid::CaseOutcome.new(
      { case: kase, facility_identifier: FACILITY, program_code: PROGRAM, outcome_code: "housed",
        outcome_on: Date.new(2026, 6, 1), recorded_by_identifier: "staff_332h", source: "staff_entry" }.merge(attrs)
    )
  end

  test "SQL bind logs filter outcome_code and outcome_on" do
    filtered = ActiveRecord::Base.filter_attributes.map(&:to_s)
    assert_includes filtered, "outcome_code"
    assert_includes filtered, "outcome_on"

    with_tenant(TENANT) do
      kase = enrolled_case("log")
      log_io = StringIO.new
      original_logger = ActiveRecord::Base.logger
      capture = ActiveSupport::Logger.new(log_io)
      capture.level = Logger::DEBUG
      ActiveRecord::Base.logger = capture
      begin
        build_outcome(kase, outcome_code: "lost_to_contact", outcome_on: Date.new(2026, 4, 17)).save!
      ensure
        ActiveRecord::Base.logger = original_logger
      end

      log_text = log_io.string
      assert_includes log_text, "[FILTERED]"
      refute_includes log_text, "lost_to_contact"
      refute_includes log_text, "2026-04-17"
    end
  end

  test "an explicit tenant_identifier other than the case's is refused" do
    with_tenant(TENANT) do
      kase = enrolled_case("xt")
      outcome = build_outcome(kase, tenant_identifier: OTHER_TENANT)
      assert_equal false, outcome.save
      assert outcome.errors[:case].any?
      assert_equal 0, Corvid::CaseOutcome.count
    end
  end

  test "a foreign case object gives the same errors as a missing case id" do
    foreign = nil
    with_tenant(OTHER_TENANT) { foreign = enrolled_case("foreign_obj") }

    with_tenant(TENANT) do
      by_object = build_outcome(foreign)
      by_missing = build_outcome(nil)
      by_missing.case_id = foreign.id + 100_000
      refute by_object.valid?
      refute by_missing.valid?
      assert_equal by_missing.errors.to_hash, by_object.errors.to_hash
    end
  end

  test "an unsaved case is refused" do
    with_tenant(TENANT) do
      kase = Corvid::Case.new(patient_identifier: "pt_332h_new", facility_identifier: FACILITY)
      outcome = build_outcome(kase)
      assert_equal false, outcome.save
      assert outcome.errors[:case].any?
    end
  end

  test "a Julian or proleptic-Gregorian Date is refused for outcome_on" do
    with_tenant(TENANT) do
      kase = enrolled_case("julian")
      [ Date.new(2026, 6, 1, Date::JULIAN), Date.new(2026, 6, 1, Date::GREGORIAN) ].each do |bad|
        outcome = build_outcome(kase, outcome_on: bad)
        refute outcome.valid?, bad.inspect
        assert outcome.errors[:outcome_on].any?
      end
    end
  end

  test "for_case refuses a non-Case argument" do
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::CaseOutcome.for_case(123) }
    end
  end
end
