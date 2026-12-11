# frozen_string_literal: true

require "uri"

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
  # adapter only when the build fingerprint still matches, the router checks
  # the reader identity alongside the fingerprint, and the entry is inside
  # the router TTL. The fingerprint is id, tenant_identifier, adapter_type,
  # endpoint, secret_ref, connector_identifier, and updated_at. An edit through
  # update_all or update_columns is noticed on the next resolve.
  #
  # endpoint, when present, is an absolute https URI with a host and without
  # userinfo, query, or fragment. The validation error does not include the
  # value. env: secret references use SecretReader::Env::ENV_REFERENCE.
  # tenant_identifier cannot have leading or trailing whitespace.
  class TenantConnectionConfig < ::ActiveRecord::Base
    self.table_name = "corvid_tenant_connection_configs"

    ADAPTER_TYPES = %w[rpms_direct rpms_connector fhir mock].freeze
    SECRET_REF_FORMAT = /\A[a-z][a-z0-9+.-]*:\S+\z/

    validates :tenant_identifier, presence: true, uniqueness: true
    validates :adapter_type, inclusion: { in: ADAPTER_TYPES }
    validates :secret_ref, format: { with: SECRET_REF_FORMAT }, allow_nil: true
    validate :tenant_identifier_is_trimmed
    validate :endpoint_is_absolute_https
    validate :env_secret_ref_matches_reader

    after_commit :invalidate_router_cache

    # Shared with AdapterFactory so an unsaved config is held to the same rule.
    # Parser errors quote the URI, so a failure returns false and is not raised.
    def self.acceptable_https_endpoint?(value)
      uri = parsed_https_endpoint(value)
      absolute_https_endpoint?(uri)
    end

    def self.parsed_https_endpoint(value)
      return unless value.is_a?(String)

      URI.parse(value)
    rescue URI::InvalidURIError, ArgumentError
      nil
    end
    private_class_method :parsed_https_endpoint

    def self.absolute_https_endpoint?(uri)
      return false unless uri.is_a?(URI::HTTPS)
      return false if uri.host.to_s.empty?

      uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?
    end
    private_class_method :absolute_https_endpoint?

    private

    def tenant_identifier_is_trimmed
      return unless tenant_identifier.is_a?(String)
      return if tenant_identifier == tenant_identifier.strip

      errors.add(:tenant_identifier, "can't have leading or trailing whitespace")
    end

    def endpoint_is_absolute_https
      return if endpoint.nil?
      return if self.class.acceptable_https_endpoint?(endpoint)

      errors.add(:endpoint, "is invalid")
    end

    def env_secret_ref_matches_reader
      return unless secret_ref.is_a?(String) && secret_ref.start_with?("env:")
      return if SecretReader::Env::ENV_REFERENCE.match?(secret_ref)

      errors.add(:secret_ref, "is invalid")
    end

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
