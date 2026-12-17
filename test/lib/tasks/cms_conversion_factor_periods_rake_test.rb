# frozen_string_literal: true

require "test_helper"
require "rake"

# Mid-year conversion-factor periods (#352) through the CMS importers and
# a few fail-closed edges of `resolve` not covered by the shared
# contract. All rates are synthetic.
class CmsConversionFactorPeriodsRakeTest < ActiveSupport::TestCase
  CY = 2026

  IMPORTERS = {
    opps: { task: "cms:opps:import_conversion_factors", model: "Corvid::OppsConversionFactor" },
    asc: { task: "cms:asc:import_conversion_factors", model: "Corvid::AscConversionFactor" }
  }.freeze

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    IMPORTERS.each_value { |cfg| Rake::Task[cfg[:task]].reenable }
    @tmpdir = Dir.mktmpdir
  end

  teardown do
    FileUtils.rm_rf(@tmpdir)
  end

  def write_csv(name, body)
    path = File.join(@tmpdir, name)
    File.write(path, body)
    path
  end

  def import(cfg, path)
    capture_io { Rake::Task[cfg[:task]].invoke(CY.to_s, path, "synthetic_label") }
  end

  IMPORTERS.each do |name, cfg|
    test "#{name}: importer loads two periods that resolve by date" do
      path = write_csv("#{name}_periods.csv", <<~CSV)
        locality,conversion_factor,wage_index,effective_date,end_date
        NATIONAL,50.0000,1.0000,2026-01-01,2026-06-30
        NATIONAL,40.0000,1.0000,2026-07-01,2026-12-31
      CSV
      import(cfg, path)
      model = cfg[:model].constantize

      jun30 = model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 6, 30))
      jul1 = model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY, 7, 1))
      assert_equal BigDecimal("50.0000"), jun30.row.conversion_factor
      assert_equal BigDecimal("40.0000"), jul1.row.conversion_factor
    end

    test "#{name}: importer loads a file without date columns as a whole-year row" do
      path = write_csv("#{name}_whole_year.csv", <<~CSV)
        locality,conversion_factor,wage_index
        NATIONAL,50.0000,1.0000
      CSV
      import(cfg, path)
      row = cfg[:model].constantize.find_by!(calendar_year: CY, locality: "NATIONAL")
      assert_nil row.effective_date
      assert_nil row.end_date
    end

    test "#{name}: importer rejects a file that repeats a whole-year row instead of keeping one" do
      path = write_csv("#{name}_duplicate.csv", <<~CSV)
        locality,conversion_factor,wage_index
        NATIONAL,50.0000,1.0000
        NATIONAL,40.0000,1.0000
      CSV
      assert_raises(ActiveRecord::RecordNotUnique) { import(cfg, path) }
    end

    test "#{name}: resolve never covers a date outside calendar_year" do
      model = cfg[:model].constantize
      model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0)
      res = model.resolve(calendar_year: CY, locality: "NATIONAL", on: Date.new(CY + 1, 1, 1))
      assert_equal :unresolved, res.status
      assert_nil res.row
    end

    test "#{name}: resolve without a date raises rather than picking a row" do
      model = cfg[:model].constantize
      model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: 50.0)
      assert_raises(ArgumentError) { model.resolve(calendar_year: CY, locality: "NATIONAL", on: nil) }
    end

    test "#{name}: the date-blind lookup is gone" do
      refute_respond_to cfg[:model].constantize, :lookup
    end
  end
end
