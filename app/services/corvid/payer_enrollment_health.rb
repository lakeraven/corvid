# frozen_string_literal: true

module Corvid
  # Report only: never decides enrollment. The tenant is checked before the
  # reader is touched, and TenantContext is not read: a blank tenant (nil,
  # empty, or whitespace) raises MissingTenantContextError, and a non-String
  # raises ArgumentError. A nil reader, or an exact NullPayerEnrollmentReader,
  # is "not_configured"; a subclass is a real reader. payers that raises, or
  # returns a non-Array, is "error" with no payers. Kept names are Strings
  # with non-blank content, copied to frozen plain Strings, then
  # deduplicated. Those copies are the report payer values and the payer:
  # passed to status. One status call that raises is UNKNOWN for that cell
  # only. Exception text is neither recorded nor logged. The reader receives
  # a frozen copy of tenant:; the caller's string is left unchanged.
  class PayerEnrollmentHealth
    class << self
      def report(tenant:, reader:)
        tenant = frozen_report_tenant(tenant)
        return not_configured if reader.nil? || reader.instance_of?(NullPayerEnrollmentReader)

        names = payer_names(reader, tenant)
        return error_report if names.nil?

        { status: "ok", payers: payer_rows(tenant, reader, names) }
      end

      private

      # Blank is a missing tenant. Never substitute TenantContext, and do
      # not compare an ambient tenant. The returned copy is frozen; the
      # caller's string is left unchanged.
      def frozen_report_tenant(tenant)
        raise MissingTenantContextError, "tenant is required" if tenant.blank?
        raise ArgumentError, "tenant must be a String" unless String === tenant

        String.new(tenant).freeze
      end

      # nil when the reader raises or does not return an Array. [] is a
      # successful read with no payers. Each kept name is a frozen plain
      # String; uniq runs on those copies.
      def payer_names(reader, tenant)
        listed = reader.payers(tenant: tenant)
        return unless listed.is_a?(Array)

        listed.filter_map { |name| frozen_payer_name(name) }.uniq
      rescue StandardError, NotImplementedError
        nil
      end

      def frozen_payer_name(name)
        return unless String === name

        copy = String.new(name)
        return if copy.blank?

        copy.freeze
      end

      def payer_rows(tenant, reader, names)
        names.map { |payer| payer_row(tenant, reader, payer) }
      end

      def payer_row(tenant, reader, payer)
        { payer: payer, enrollments: enrollments_for(tenant, reader, payer) }
      end

      def enrollments_for(tenant, reader, payer)
        PayerEnrollment::TRANSACTION_TYPES.index_with do |transaction_type|
          cell_status(tenant, reader, payer, transaction_type)
        end
      end

      def cell_status(tenant, reader, payer, transaction_type)
        raw = reader.status(tenant: tenant, payer: payer, transaction_type: transaction_type)
        PayerEnrollment.normalize_status(raw)
      rescue StandardError, NotImplementedError
        PayerEnrollment::UNKNOWN
      end

      def not_configured
        { status: "not_configured", payers: [] }
      end

      def error_report
        { status: "error", payers: [] }
      end
    end
  end
end
