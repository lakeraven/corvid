# frozen_string_literal: true

require "test_helper"
require "rake"

# #370: the CF import tasks load the two-column canonical CSV
# (`locality,conversion_factor`) and still accept the legacy three-column
# release CSVs, ignoring their wage_index column.
class CmsConversionFactorRakeTest < ActiveSupport::TestCase
  TASKS = {
    "cms:asc:import_conversion_factors" => Corvid::AscConversionFactor,
    "cms:opps:import_conversion_factors" => Corvid::OppsConversionFactor
  }.freeze

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    TASKS.each_key { |name| Rake::Task[name].reenable }
    @tmpdir = Dir.mktmpdir
  end

  teardown do
    FileUtils.rm_rf(@tmpdir)
  end

  def run_task(name, csv, year: "2026", label: "synthetic_cf")
    path = File.join(@tmpdir, "#{name.tr(':', '_')}.csv")
    File.write(path, csv)
    capture_io { Rake::Task[name].invoke(year, path, label) }
  ensure
    Rake::Task[name].reenable
  end

  test "cms:asc:import_conversion_factors imports a two-column CSV" do
    run_task("cms:asc:import_conversion_factors", "locality,conversion_factor\nNATIONAL,56.322\n01,57.100\n")

    rows = Corvid::AscConversionFactor.where(calendar_year: 2026)
    assert_equal 2, rows.count
    assert_equal BigDecimal("56.322"), rows.find_by!(locality: "NATIONAL").conversion_factor
    assert_equal BigDecimal("57.1"), rows.find_by!(locality: "01").conversion_factor
    assert_equal "synthetic_cf", rows.find_by!(locality: "NATIONAL").release_label
  end

  test "cms:opps:import_conversion_factors imports a two-column CSV" do
    run_task("cms:opps:import_conversion_factors", "locality,conversion_factor\nNATIONAL,89.169\n01,90.250\n")

    rows = Corvid::OppsConversionFactor.where(calendar_year: 2026)
    assert_equal 2, rows.count
    assert_equal BigDecimal("89.169"), rows.find_by!(locality: "NATIONAL").conversion_factor
    assert_equal BigDecimal("90.25"), rows.find_by!(locality: "01").conversion_factor
  end

  test "cms:asc:import_conversion_factors imports a legacy three-column CSV without storing wage_index" do
    run_task("cms:asc:import_conversion_factors", "locality,conversion_factor,wage_index\nNATIONAL,56.322,1.0\n")

    cf = Corvid::AscConversionFactor.find_by!(calendar_year: 2026, locality: "NATIONAL")
    assert_equal BigDecimal("56.322"), cf.conversion_factor
    refute cf.has_attribute?(:wage_index)
  end

  test "cms:opps:import_conversion_factors imports a legacy three-column CSV without storing wage_index" do
    run_task("cms:opps:import_conversion_factors", "locality,conversion_factor,wage_index\nNATIONAL,89.169,1.0\n")

    cf = Corvid::OppsConversionFactor.find_by!(calendar_year: 2026, locality: "NATIONAL")
    assert_equal BigDecimal("89.169"), cf.conversion_factor
    refute cf.has_attribute?(:wage_index)
  end
end
