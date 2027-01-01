# frozen_string_literal: true

module Corvid
  # Identifier, tenant, and append-only checks shared by payer gap records.
  module PayerGapIdentifiers
    extend ActiveSupport::Concern

    IDENTIFIER = /\A[A-Za-z0-9._-]{1,64}\z/

    included do
      before_validation :require_present_tenant
      before_update { throw(:abort) }
      before_destroy { throw(:abort) }
    end

    class_methods do
      def ascii_text?(value)
        value.is_a?(::String) && value.encoding.ascii_compatible? && value.valid_encoding?
      end

      def identifier?(value) = ascii_text?(value) && IDENTIFIER.match?(value)
    end

    # Presence calls String#blank?, which raises unless the String is ascii_text?.
    def read_attribute_for_validation(attr)
      value = super
      return nil if value.is_a?(::String) && !self.class.ascii_text?(value)

      value
    end

    private

    def raw(attr) = read_attribute_before_type_cast(attr)

    def require_present_tenant
      tenant = TenantContext.current_tenant_identifier || tenant_identifier
      return if self.class.ascii_text?(tenant) && !tenant.strip.empty?

      raise MissingTenantContextError, "current_tenant_identifier not set"
    end

    def check_tenant_and_facility
      tenant_raw = raw(:tenant_identifier)
      errors.add(:tenant_identifier, :invalid) unless self.class.identifier?(tenant_raw.nil? ? tenant_identifier : tenant_raw)
      errors.add(:tenant_identifier, :invalid) if tenant_identifier != TenantContext.current_tenant_identifier
      errors.add(:facility_identifier, :invalid) unless raw(:facility_identifier).nil? || self.class.identifier?(raw(:facility_identifier))
    end
  end
end
