# frozen_string_literal: true

require "rails/engine"
require "active_job"
require "aasm"
# Loaded here because Bundler.require skips gemspec dependencies. Engine
# migrations pass sql_definition: to create_function / create_trigger so a
# host app needs no db/functions or db/triggers files.
require "fx"
require "money-rails"
require "ostruct"

module Corvid
  class Engine < ::Rails::Engine
    isolate_namespace Corvid

    # Append engine migrations to the host app's migration paths.
    initializer "corvid.append_migrations" do |app|
      config.paths["db/migrate"].expanded.each do |expanded_path|
        unless app.config.paths["db/migrate"].include?(expanded_path)
          app.config.paths["db/migrate"] << expanded_path
        end
      end
    end

    # Money-rails defaults per ADR 0004. Every monetized model declares
    # `monetize ..., with_model_currency: :currency_iso` so cross-currency
    # arithmetic raises by default. Global default is USD; international
    # tenants set per-row currency_iso when those onboardings happen.
    initializer "corvid.money_rails" do
      MoneyRails.configure do |config|
        config.default_currency = :usd
        config.no_cents_if_whole = false
        config.symbol = false
        config.locale_backend = :i18n
      end
    end

    # SQL bind logging reads ActiveRecord::Base.filter_attributes, not the
    # model's own filter. Register the Medicaid renewal names at boot so
    # they are filtered before MedicaidRenewal is autoloaded. Union so a
    # second boot or a repeated hook does not append duplicates. Narrow
    # on purpose: the member token and the renewal due date only, the
    # same pair as MedicaidRenewal::FILTERED_ATTRIBUTES.
    initializer "corvid.medicaid_renewal_filter_attributes", after: "active_record.set_filter_attributes" do
      ActiveSupport.on_load(:active_record) do
        self.filter_attributes |= %w[patient_identifier renewal_due_on]
      end
    end

    # Same reason for case outcomes (corvid#332): the outcome code and its
    # date are PHI, so they are filtered from SQL bind logs before
    # CaseOutcome is autoloaded. The same pair as
    # CaseOutcome::FILTERED_ATTRIBUTES.
    initializer "corvid.case_outcome_filter_attributes", after: "active_record.set_filter_attributes" do
      ActiveSupport.on_load(:active_record) do
        self.filter_attributes |= %w[outcome_code outcome_on]
      end
    end

    initializer "corvid.payer_gap_filter_attributes", after: "active_record.set_filter_attributes" do
      ActiveSupport.on_load(:active_record) do
        self.filter_attributes |= %w[patient_identifier member_token]
      end
    end
  end
end
