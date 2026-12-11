# frozen_string_literal: true

module Corvid
  # Per-tenant adapter connection settings (ADR 0006 Decision 4). The row
  # holds a secret reference (secret_ref), never a secret value (Decision 3).
  # Not TenantScoped: AdapterRouter looks up any tenant by identifier,
  # including when no ambient tenant is set.
  #
  # after_commit drops this process's cached adapter for the tenant, and for
  # the previous tenant identifier when that column changed, so this process
  # rebuilds on the next resolve. Other processes do not run this callback.
  # They reload the row on every AdapterRouter.resolve and reuse a cached
  # adapter only when the config id and updated_at still match and the entry
  # is inside the router TTL.
  class TenantConnectionConfig < ::ActiveRecord::Base
    self.table_name = "corvid_tenant_connection_configs"

    ADAPTER_TYPES = %w[rpms_direct rpms_connector fhir mock].freeze
    SECRET_REF_FORMAT = /\A[a-z][a-z0-9+.-]*:\S+\z/

    validates :tenant_identifier, presence: true, uniqueness: true
    validates :adapter_type, inclusion: { in: ADAPTER_TYPES }
    validates :secret_ref, format: { with: SECRET_REF_FORMAT }, allow_nil: true

    after_commit :invalidate_router_cache

    private

    def invalidate_router_cache
      AdapterRouter.invalidate(tenant_identifier)
      prior = replaced_tenant_identifier
      AdapterRouter.invalidate(prior) if prior
    end

    def replaced_tenant_identifier
      change = previous_changes["tenant_identifier"]
      return if change.nil?

      prior = change[0]
      return if prior.blank? || prior == tenant_identifier

      prior
    end
  end
end
