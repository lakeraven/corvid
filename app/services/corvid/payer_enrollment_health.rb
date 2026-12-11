# frozen_string_literal: true

module Corvid
  # Report only: never decides enrollment. The tenant is checked before the
  # reader is touched, and TenantContext is not read. nil raises
  # MissingTenantContextError; a non-String raises ArgumentError; the plain
  # copy is then blank-checked, so empty, whitespace, or a String subclass
  # whose blank? returns false raises MissingTenantContextError. A nil reader, or an
  # exact NullPayerEnrollmentReader, is "not_configured"; a subclass is a
  # real reader. payers that raises, or returns a non-Array, is "error"
  # with no payers. Array === accepts a subclass, and Array.new copies it
  # to a plain Array before filter_map. Each name is a plain String copy.
  # ASCII-8BIT is retagged UTF-8; any other non-UTF-8 encoding is encoded,
  # and EncodingError drops that name. Invalid UTF-8 and blank names are
  # dropped one at a time and do not make the report "error". Kept names
  # are frozen, then deduplicated. Those copies are the report payer values
  # and the payer: passed to status. One status call that raises is UNKNOWN
  # for that cell only. Exception text is neither recorded nor logged. The
  # reader receives a frozen copy of tenant:; the caller's string is left
  # unchanged.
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

      # nil first, then a String check, then a blank check on the plain
      # copy. Never substitute TenantContext, and do not compare an ambient
      # tenant. The returned copy is frozen; the caller's string is left
      # unchanged.
      def frozen_report_tenant(tenant)
        raise MissingTenantContextError, "tenant is required" if tenant.nil?
        raise ArgumentError, "tenant must be a String" unless String === tenant

        copy = String.new(tenant)
        raise MissingTenantContextError, "tenant is required" if copy.blank?

        copy.freeze
      end

      # nil when the reader raises or does not return an Array. [] is a
      # successful read with no payers. A subclass is copied with Array.new
      # so filter_map and map overrides are not called. Each kept name is a
      # frozen plain String; uniq runs on those copies. One bad name is
      # dropped and does not fail the read.
      def payer_names(reader, tenant)
        listed = reader.payers(tenant: tenant)
        return unless Array === listed

        Array.new(listed).filter_map { |name| frozen_payer_name(name) }.uniq
      rescue StandardError, NotImplementedError
        nil
      end

      # Plain copy, then UTF-8. ASCII-8BIT is retagged; other encodings are
      # encoded, and EncodingError drops the name. Invalid encoding and
      # blank copies are dropped. The kept copy is frozen.
      def frozen_payer_name(name)
        return unless String === name

        copy = utf8_payer_name(String.new(name))
        return if copy.nil? || !copy.valid_encoding?
        return if copy.blank?

        copy.freeze
      end

      def utf8_payer_name(copy)
        return copy if copy.encoding == Encoding::UTF_8
        return copy.force_encoding(Encoding::UTF_8) if copy.encoding == Encoding::ASCII_8BIT

        copy.encode(Encoding::UTF_8)
      rescue EncodingError
        nil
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
