# frozen_string_literal: true

module Corvid
  # A practitioner a tenant may refer to. specialty_code and accepts_ihs_chs
  # are nil when unknown, and nil is never a match.
  class NetworkProvider < ::ActiveRecord::Base
    self.table_name = "corvid_network_providers"

    include TenantScoped

    validates :practitioner_identifier, presence: true,
              uniqueness: { scope: :tenant_identifier }
    validates :accepts_ihs_chs, inclusion: { in: [ true, false, nil ] }
    # A blank string is not unknown. Only nil means the specialty is unknown.
    validates :specialty_code, presence: { allow_nil: true }
  end
end
