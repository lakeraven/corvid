# frozen_string_literal: true

module Corvid
  # CMS OPPS Addendum Q add-on payment for drugs furnished by IHS and
  # tribal hospitals (#341), per HCPCS, calendar year and facility class.
  # National reference data: no tenant column. Rows are written only by
  # OppsTribalDrugAddonLoader from a checksum-verified source file.
  class OppsTribalDrugAddon < ::ActiveRecord::Base
    self.table_name = "corvid_opps_tribal_drug_addons"

    FACILITY_CLASSES = %w[ihs tribal].freeze
    SHA256_FORMAT = /\A[0-9a-f]{64}\z/
    HTTPS_FORMAT = %r{\Ahttps://}
    HCPCS_FORMAT = /\A[A-Z0-9]{5}\z/
    YEAR_RANGE = (2000..2100)

    validates :calendar_year, presence: true, inclusion: { in: YEAR_RANGE }
    validates :hcpcs_code, presence: true, format: { with: HCPCS_FORMAT }
    validates :facility_class, presence: true, inclusion: { in: FACILITY_CLASSES }
    validates :addon_payment, presence: true, numericality: { greater_than: 0 }
    validates :release_label, presence: true
    validates :source_url, presence: true, format: { with: HTTPS_FORMAT }
    validates :source_checksum_sha256, presence: true, format: { with: SHA256_FORMAT }

    scope :for_year, ->(year) { where(calendar_year: year) }
  end
end
