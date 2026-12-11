# frozen_string_literal: true

module Corvid
  # Report only: never decides enrollment. A nil reader, or a
  # NullPayerEnrollmentReader (no enrollment source configured), is
  # "not_configured". payers that raises, or returns a non-Array, is "error"
  # with no payers. One status call that raises is UNKNOWN for that cell
  # only. Exception text is neither recorded nor logged. The reader receives
  # a frozen copy of tenant:; the caller's string is left unchanged.
  class PayerEnrollmentHealth
    class << self
      def report(tenant:, reader:)
        return not_configured if reader.nil? || reader.is_a?(NullPayerEnrollmentReader)

        tenant = tenant.dup.freeze
        names = payer_names(reader, tenant)
        return error_report if names.nil?

        { status: "ok", payers: payer_rows(tenant, reader, names) }
      end

      private

      # nil when the reader raises or does not return an Array. [] is a
      # successful read with no payers.
      def payer_names(reader, tenant)
        listed = reader.payers(tenant: tenant)
        return unless listed.is_a?(Array)

        listed.select { |name| payer_name?(name) }.uniq
      rescue StandardError, NotImplementedError
        nil
      end

      def payer_name?(name)
        name.is_a?(String) && name.present?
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
