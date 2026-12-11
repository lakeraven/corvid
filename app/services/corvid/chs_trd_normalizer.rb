# frozen_string_literal: true

require "csv"
require "date"
require "bigdecimal"
require "pathname"

module Corvid
  # Normalizes a CHS Document Transaction Report (TRD) into rows for the
  # PRC overpayment analyzer. First slice of CHS TRD ingestion (corvid#385).
  #
  # The TRD print-to-file column layout is not yet documented, so this
  # normalizer accepts the canonical CSV shape only. The report artifacts
  # listed below are tolerated and recorded in `skipped` instead of being
  # read as rows.
  #
  #   document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
  #   1234567,12345,ACME REGIONAL HOSPITAL,99213,2024-06-15,180.00
  #
  # `normalize` accepts a String of CSV text, an IO (responds to `read`),
  # or a Pathname (read in binary). A leading UTF-8 BOM is stripped. Input
  # is processed physical line by physical line: split on "\n", then one
  # trailing "\r" removed. Each line is parsed on its own with
  # CSV.parse_line, so one malformed line is rejected with its physical
  # line number and later lines still run. A quoted field spanning two
  # physical lines is rejected; that fail-closed behavior is intended. A
  # line that is not valid UTF-8 is rejected with reason "invalid encoding".
  #
  # `line` is the 1-indexed physical line, and the header counts.
  #
  # Returns `{ rows:, rejects:, skipped: }`.
  #   skipped: [{ line:, kind: }] with kind :blank, :banner, :header, or :totals
  #   rejects: [{ line:, reason: }]
  #
  # Classification, after leading form feeds are removed for classification
  # only: blank; banner ("press return/enter to continue", or a line with no
  # comma that matches PAGE n); the first remaining line as the header; a
  # repeated header; a line with no comma; a field-count mismatch; a totals
  # line; otherwise a data row.
  #
  # Data rows fail closed. A reason names the field, never the value.
  # document_number and vendor_name are required strings. procedure_code is
  # stripped, upcased, and must be five alphanumeric characters.
  # service_date must be a real calendar date in the literal YYYY-MM-DD
  # shape. paid_amount is required and becomes an integer number of cents
  # computed without Float and without BigDecimal rounding; the row carries
  # paid_amount_cents and paid_amount = BigDecimal(cents) / 100.
  # patient_dfn, when the column is present and non-blank, must be digits.
  # Other optional columns are stripped pass-through (blank or absent is
  # nil). Columns are looked up by stripped header name, not by position.
  #
  # A header that omits a required column raises ArgumentError naming only
  # the missing column names. Input with no header line raises ArgumentError
  # with a fixed message. Nothing from the input is placed in a reject
  # reason, an exception message, or a log line. This normalizer does not log.
  #
  # Required columns: document_number, vendor_name, procedure_code,
  # service_date, paid_amount.
  # Optional columns: patient_dfn, place_of_service, modifiers, drg, apc,
  # facility_zip.
  module ChsTrdNormalizer
    REQUIRED_COLUMNS = %w[
      document_number vendor_name procedure_code service_date paid_amount
    ].freeze

    OPTIONAL_COLUMNS = %w[
      patient_dfn place_of_service modifiers drg apc facility_zip
    ].freeze

    PASS_THROUGH_COLUMNS = (OPTIONAL_COLUMNS - %w[patient_dfn]).freeze

    TOTALS_VALUE_COLUMNS = %w[vendor_name procedure_code service_date].freeze

    BOM = "\xEF\xBB\xBF".b
    NEWLINE = "\n".b
    CARRIAGE_RETURN = "\r".b

    NO_HEADER_MESSAGE = "CHS TRD CSV has no header row"

    PRESS_CONTINUE_PATTERN = /press (return|enter) to continue/i
    PAGE_BANNER_PATTERN = /\bPAGE\s+\d+\b/i
    TOTALS_PATTERN = /\A(GRAND\s+TOTAL|SUBTOTAL|TOTAL)\b/i
    PROCEDURE_CODE_PATTERN = /\A[0-9A-Z]{5}\z/
    SERVICE_DATE_PATTERN = /\A\d{4}-\d{2}-\d{2}\z/
    PATIENT_DFN_PATTERN = /\A\d+\z/
    PAID_AMOUNT_PATTERN = /\A\$?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?\z/
    BLANK_LINE_PATTERN = /\A\s*\z/

    def self.normalize(input)
      state = fresh_state
      each_physical_line(read_bytes(input)) do |line_number, text|
        dispatch_line(state, line_number, text)
      end
      raise ArgumentError, NO_HEADER_MESSAGE if state[:header].nil?

      { rows: state[:rows], rejects: state[:rejects], skipped: state[:skipped] }
    end

    def self.fresh_state
      { rows: [], rejects: [], skipped: [], header: nil, header_key: nil, columns: nil }
    end
    private_class_method :fresh_state

    def self.read_bytes(input)
      raw_input(input).to_s.b.delete_prefix(BOM)
    end
    private_class_method :read_bytes

    def self.raw_input(input)
      return input.binread if input.is_a?(Pathname)
      return input.read if input.respond_to?(:read)

      input.to_s
    end
    private_class_method :raw_input

    def self.each_physical_line(raw)
      raw.split(NEWLINE).each_with_index do |line, index|
        yield index + 1, decode_line(line.delete_suffix(CARRIAGE_RETURN))
      end
    end
    private_class_method :each_physical_line

    def self.decode_line(line)
      text = line.dup.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : :invalid_encoding
    end
    private_class_method :decode_line

    def self.dispatch_line(state, line_number, text)
      return reject_line(state, line_number, "invalid encoding") if text == :invalid_encoding

      kind = preamble_kind(text)
      return skip_line(state, line_number, kind) if kind

      cells = parse_cells(text)
      return reject_line(state, line_number, "malformed CSV line") if cells.nil?

      route_parsed_line(state, line_number, text, cells)
    end
    private_class_method :dispatch_line

    def self.preamble_kind(text)
      body = text.sub(/\A\f+/, "")
      return :blank if body.match?(BLANK_LINE_PATTERN)
      return :banner if banner?(body)

      nil
    end
    private_class_method :preamble_kind

    def self.banner?(text)
      text.match?(PRESS_CONTINUE_PATTERN) ||
        (!text.include?(",") && text.match?(PAGE_BANNER_PATTERN))
    end
    private_class_method :banner?

    def self.parse_cells(text)
      CSV.parse_line(text)
    rescue CSV::MalformedCSVError
      nil
    end
    private_class_method :parse_cells

    def self.route_parsed_line(state, line_number, text, cells)
      return take_header(state, cells) if state[:header].nil?

      classify_record(state, line_number, text, cells)
    end
    private_class_method :route_parsed_line

    def self.take_header(state, cells)
      names = cells.map { |cell| cell.to_s.strip }
      missing = REQUIRED_COLUMNS - names
      raise ArgumentError, missing_columns_message(missing) if missing.any?

      state[:header] = names
      state[:header_key] = names.map(&:downcase)
      state[:columns] = index_columns(names)
    end
    private_class_method :take_header

    # `missing` is a subset of REQUIRED_COLUMNS, never header cells.
    def self.missing_columns_message(missing)
      "missing required columns: #{missing.join(', ')}"
    end
    private_class_method :missing_columns_message

    def self.index_columns(names)
      names.each_with_index.with_object({}) do |(name, index), columns|
        columns[name] ||= index
      end
    end
    private_class_method :index_columns

    def self.classify_record(state, line_number, text, cells)
      body = text.sub(/\A\f+/, "")
      if repeated_header?(state, cells)
        skip_line(state, line_number, :header)
      elsif !body.include?(",")
        reject_line(state, line_number, "unrecognized line")
      elsif cells.length != state[:header].length
        reject_line(state, line_number, "field count does not match header")
      elsif totals_line?(cells)
        classify_totals(state, line_number, cells)
      else
        store_row(state, line_number, cells)
      end
    end
    private_class_method :classify_record

    def self.repeated_header?(state, cells)
      cells.map { |cell| cell.to_s.strip.downcase } == state[:header_key]
    end
    private_class_method :repeated_header?

    def self.totals_line?(cells)
      cells[0].to_s.strip.match?(TOTALS_PATTERN)
    end
    private_class_method :totals_line?

    def self.classify_totals(state, line_number, cells)
      if totals_blank?(state[:columns], cells)
        skip_line(state, line_number, :totals)
      else
        reject_line(state, line_number, "totals line carries row data")
      end
    end
    private_class_method :classify_totals

    def self.totals_blank?(columns, cells)
      TOTALS_VALUE_COLUMNS.all? { |name| present_string(columns, cells, name).nil? }
    end
    private_class_method :totals_blank?

    def self.store_row(state, line_number, cells)
      reason = row_rejection_reason(state[:columns], cells)
      if reason
        reject_line(state, line_number, reason)
      else
        state[:rows] << row_hash(state[:columns], cells)
      end
    end
    private_class_method :store_row

    def self.row_rejection_reason(columns, cells)
      return "missing required field: document_number" if present_string(columns, cells, "document_number").nil?
      return "missing required field: vendor_name" if present_string(columns, cells, "vendor_name").nil?
      return "malformed procedure_code" if procedure_code(columns, cells).nil?
      return "malformed service_date" if service_date(columns, cells).nil?
      return "malformed paid_amount" if paid_amount_cents(columns, cells).nil?
      return "malformed patient_dfn" unless patient_dfn_valid?(columns, cells)

      nil
    end
    private_class_method :row_rejection_reason

    def self.present_string(columns, cells, name)
      index = columns[name]
      return nil if index.nil?

      value = cells[index].to_s.strip
      value.empty? ? nil : value
    end
    private_class_method :present_string

    def self.procedure_code(columns, cells)
      code = present_string(columns, cells, "procedure_code")&.upcase
      return nil if code.nil? || !code.match?(PROCEDURE_CODE_PATTERN)

      code
    end
    private_class_method :procedure_code

    def self.service_date(columns, cells)
      value = present_string(columns, cells, "service_date")
      return nil if value.nil? || !value.match?(SERVICE_DATE_PATTERN)

      Date.iso8601(value).iso8601
    rescue ArgumentError
      nil
    end
    private_class_method :service_date

    def self.paid_amount_cents(columns, cells)
      raw = present_string(columns, cells, "paid_amount")
      return nil if raw.nil? || !raw.match?(PAID_AMOUNT_PATTERN)

      whole, frac = raw.delete("$").delete(",").split(".", 2)
      frac = "" if frac.nil?
      Integer(whole, 10) * 100 + Integer(frac.ljust(2, "0"), 10)
    rescue ArgumentError
      nil
    end
    private_class_method :paid_amount_cents

    def self.patient_dfn_valid?(columns, cells)
      value = present_string(columns, cells, "patient_dfn")
      value.nil? || value.match?(PATIENT_DFN_PATTERN)
    end
    private_class_method :patient_dfn_valid?

    def self.row_hash(columns, cells)
      cents = paid_amount_cents(columns, cells)
      core_fields(columns, cells).merge(money_fields(cents), pass_through_fields(columns, cells))
    end
    private_class_method :row_hash

    def self.core_fields(columns, cells)
      {
        document_number: present_string(columns, cells, "document_number"),
        patient_dfn: present_string(columns, cells, "patient_dfn"),
        vendor_name: present_string(columns, cells, "vendor_name"),
        procedure_code: procedure_code(columns, cells),
        service_date: service_date(columns, cells)
      }
    end
    private_class_method :core_fields

    def self.money_fields(cents)
      {
        paid_amount: BigDecimal(cents) / 100,
        paid_amount_cents: cents
      }
    end
    private_class_method :money_fields

    def self.pass_through_fields(columns, cells)
      PASS_THROUGH_COLUMNS.to_h do |name|
        [ name.to_sym, present_string(columns, cells, name) ]
      end
    end
    private_class_method :pass_through_fields

    def self.reject_line(state, line_number, reason)
      state[:rejects] << { line: line_number, reason: reason }
    end
    private_class_method :reject_line

    def self.skip_line(state, line_number, kind)
      state[:skipped] << { line: line_number, kind: kind }
    end
    private_class_method :skip_line
  end
end
