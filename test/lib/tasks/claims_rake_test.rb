# frozen_string_literal: true

require "test_helper"
require "rake"
require "json"
require "fileutils"

# Pins corvid:claims:replay (lib/tasks/claims.rake) — spec for issue #1255.
class ClaimsRakeTest < ActiveSupport::TestCase
  TENANT = "tnt_example"
  FISCAL_YEAR = "2001"
  RAKE_PATH = Corvid::Engine.root.join("lib/tasks/claims.rake").to_s
  TASK_NAME = "corvid:claims:replay"

  setup do
    Corvid::FeeScheduleEntry.delete_all
    Corvid::FeeScheduleEntry.create!(
      cpt_code: "99213",
      locality: "02",
      effective_date: Date.new(2001, 3, 17),
      work_rvu: 1.0,
      pe_rvu: 0,
      mp_rvu: 0,
      work_gpci: 1.0,
      pe_gpci: 1.0,
      mp_gpci: 1.0,
      conversion_factor: 120.0,
      release_label: "cms_pfs_fy2001_example"
    )
    Corvid::CahFacility.create!(
      ccn: "CAH-UNRELATED-001",
      facility_name: "Unrelated synthetic CAH",
      effective_date: Date.new(2000, 1, 1)
    )
    seed_minimal_obligation!
  end

  teardown do
    Corvid::CahFacility.unscoped.delete_all
  end

  def load_replay_task!
    flunk "expected rake task at #{RAKE_PATH}" unless File.exist?(RAKE_PATH)

    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task[TASK_NAME].reenable
  end

  test "corvid:claims:replay writes CSV and JSON under the tenant subdirectory" do
    load_replay_task!

    Dir.mktmpdir do |out_dir|
      capture_io { Rake::Task[TASK_NAME].invoke(TENANT, FISCAL_YEAR, out_dir) }

      tenant_dir = File.join(out_dir, TENANT)
      csv_path = File.join(tenant_dir, "claims_replay.csv")
      json_path = File.join(tenant_dir, "claims_replay.json")

      assert_path_exists csv_path
      assert_path_exists json_path

      csv_body = File.read(csv_path)
      assert_includes csv_body, "replay"
      assert_includes csv_body, "OB-RAKE-001"

      parsed = JSON.parse(File.read(json_path))
      assert_equal true, parsed["replay"]
      assert_equal TENANT, parsed["tenant"]
      assert parsed["claims"].is_a?(Array)
    end
  end

  test "corvid:claims:replay aborts when required arguments are missing" do
    load_replay_task!

    assert_raises(SystemExit) do
      capture_io { Rake::Task[TASK_NAME].invoke }
    end
  end

  test "corvid:claims:replay refuses path-like tenant identifiers without writing" do
    load_replay_task!

    Dir.mktmpdir do |out_dir|
      bad_tenant = "../escape"
      assert_raises(SystemExit) do
        capture_io { Rake::Task[TASK_NAME].invoke(bad_tenant, FISCAL_YEAR, out_dir) }
      end

      refute Dir.exist?(File.join(out_dir, bad_tenant))
      refute_predicate Dir.glob(File.join(out_dir, "**", "claims_replay.*")), :any?
    end
  end

  test "corvid:claims:replay aborts without writing when fiscal_year is not four digits" do
    load_replay_task!

    Dir.mktmpdir do |out_dir|
      assert_raises(SystemExit) do
        capture_io { Rake::Task[TASK_NAME].invoke(TENANT, "20o1", out_dir) }
      end

      refute Dir.exist?(File.join(out_dir, TENANT))
      refute_predicate Dir.glob(File.join(out_dir, "**", "claims_replay.*")), :any?
    end
  end

  private

  def seed_minimal_obligation!
    with_tenant(TENANT) do
      ob = Corvid::PrcObligation.create!(
        facility_identifier: "SEA",
        obligation_id: "OB-RAKE-001",
        vendor_id: "VEND-RAKE",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        billed_amount_cents: 18_000,
        paid_amount_cents: 18_000,
        fiscal_year: 2001,
        source_file: "fy01.prc",
        imported_at: Time.current
      )
      Corvid::PrcPayment.create!(
        prc_obligation: ob,
        payment_id: "PMT-RAKE-001",
        amount_cents: 18_000,
        paid_date: Date.new(2001, 3, 17)
      )
    end
  end
end
