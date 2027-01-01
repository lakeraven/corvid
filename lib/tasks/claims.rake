# frozen_string_literal: true

require "fileutils"

namespace :corvid do
  namespace :claims do
    desc "Replay previously paid PRC claims against Corvid pricing (read-only)"
    task :replay, [ :tenant, :fiscal_year, :out_dir ] => :environment do |_t, args|
      tenant = args[:tenant]
      fiscal_year = args[:fiscal_year]
      out_dir = args[:out_dir]
      usage = "Usage: rake corvid:claims:replay[tenant,fiscal_year,out_dir]"
      abort usage if [ tenant, fiscal_year, out_dir ].any? { |v| v.to_s.strip.empty? }
      abort usage unless fiscal_year.to_s.match?(/\A\d{4}\z/)
      abort "Refusing path-like tenant identifier" if tenant.include?("/") || tenant.include?("\\") || tenant.include?("..") || tenant == "."

      report = Corvid::Claims::Replay.run(tenant: tenant, fiscal_year: fiscal_year)
      tenant_dir = File.join(out_dir, tenant)
      FileUtils.mkdir_p(tenant_dir)
      File.write(File.join(tenant_dir, "claims_replay.csv"), report.to_csv)
      File.write(File.join(tenant_dir, "claims_replay.json"), report.to_json)
      puts "Wrote claims replay for tenant #{tenant} fiscal year #{fiscal_year} to #{tenant_dir}; #{report.summary[:claims_replayed]} claims replayed"
    end
  end
end
