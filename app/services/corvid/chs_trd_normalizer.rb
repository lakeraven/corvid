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
  # trailing "\r" removed from each piece, including a final line that was
  # not terminated by "\n".
  #
  # Each line is then checked, in order, before it can be skipped or
  # become the header. A line that is not valid UTF-8 is rejected with
  # reason "invalid encoding". A line that still contains "\r" is rejected
  # with reason "embedded carriage return"; it is not classified as a
  # banner or a blank, and it cannot become the header. A file separated
  # only by carriage returns is one such line, so it has no header and
  # raises the fixed no-header ArgumentError. A line containing a character
  # in "\x00"-"\x08", "\x0B", "\x0E"-"\x1F", DEL ("\x7F"), or a C1 control
  # (U+0080 through U+009F) is rejected with reason "control character in
  # line". C1 controls are matched on the decoded UTF-8 line. Tab and LF
  # are not those controls; CR uses the carriage-return reason. A leading
  # run of form feeds is not a control character and is removed for blank
  # and banner classification only (a form feed left on the first field is
  # removed when that cell is stripped). A form feed anywhere else in the
  # line is rejected with the same control-character reason. These checks
  # run before banner or blank classification and before the first header
  # is detected. After the first header is taken, the raw header-like
  # check below runs before these gates.
  #
  # Each remaining line is parsed on its own with CSV.parse_line, so one
  # malformed line is rejected with its physical line number and later
  # lines still run. A quoted field spanning two physical lines is
  # rejected; that fail-closed behavior is intended.
  #
  # `line` is the 1-indexed physical line, and the header counts.
  #
  # Returns `{ rows:, rejects:, skipped: }`.
  #   skipped: [{ line:, kind: }] with kind :blank, :banner, :header, or :totals
  #   rejects: [{ line:, reason: }]
  #
  # Classification of a line that is not header-like, after a leading run
  # of form feeds is removed for classification only: blank; banner; the
  # first remaining line as the header; a repeated header; a conflicting
  # header; a line with no comma; a field-count mismatch; a totals line;
  # otherwise a data row.
  # A comma-free line is a banner when it matches "press return/enter to
  # continue" and contains no Unicode number (`/\p{N}/`), or when it ends
  # with a PAGE n token and contains no Unicode number once that trailing
  # token is removed. The PAGE token itself still matches ASCII digits
  # (`\d`) only, so a fullwidth or Arabic-Indic digit elsewhere on the
  # line keeps it from being a banner. A line that contains a comma is
  # never a banner. It falls through to CSV parsing and normal
  # validation, even when a field contains the press-return text. Any
  # other comma-free line that is not a conflicting header is an
  # unrecognized line after the header, or a header candidate before it.
  # A header-like line after the first header never reaches that step.
  #
  # After the first header is taken, the conflicting-header check runs on
  # the raw line before the other gates. Each physical line is matched on
  # its raw bytes, after the per-line trailing "\r" removal and before
  # UTF-8 decoding, ahead of the encoding, carriage-return,
  # control-character, blank/banner, and CSV-parse gates. The line is
  # header-like when it matches, case-insensitively, a required column
  # name as a token not adjacent to an ASCII letter, digit, or
  # underscore. A header-like line is skipped as a repeated header only
  # when it passes every one of those gates, parses, and is an identical
  # repeated header. Every other header-like line rejects the whole file.
  # The message carries the line number only, because later rows would be
  # read through a stale column map. Re-mapping to the new header is
  # deliberately not done. A parsed line in which any cell equals a
  # required column name after the cell strip and a downcase comparison
  # is still a conflicting header.
  #
  # Every cell is read after stripping leading and trailing Unicode
  # whitespace, Unicode format characters, and default ignorable code
  # points
  # (`/\A[[:space:]\p{Cf}\p{Default_Ignorable_Code_Point}]+|[[:space:]\p{Cf}\p{Default_Ignorable_Code_Point}]+\z/`).
  # A value empty after that strip is missing. The strip applies to
  # required fields, optional fields, totals blank checks, repeated-header
  # comparison, conflicting-header comparison, and header names. Optional
  # pass-through columns and the totals blank checks keep that
  # empty-after-strip rule.
  #
  # Data rows fail closed. A reason names the field, never the value.
  # document_number and vendor_name are required text fields. Each is
  # present only when the edge-stripped value contains at least one
  # Unicode letter or number (`/[\p{L}\p{N}]/`); otherwise the reason is
  # "missing required field: <field>". The other required fields keep
  # their strict shapes. procedure_code is stripped, must match
  # `/\A[0-9A-Za-z]{5}\z/`, and only then is upcased with `upcase(:ascii)`.
  # service_date must be a real calendar date in the literal YYYY-MM-DD
  # shape. paid_amount is required and
  # becomes an integer number of cents computed without Float and without
  # BigDecimal rounding; the row carries paid_amount_cents and
  # paid_amount = BigDecimal(cents) / 100. The accepted shape is
  # `/\A\$?(?:[1-9]\d{0,2}(?:,\d{3})+|\d+)(?:\.\d{1,2})?\z/`, so a
  # thousands-grouped amount must start with a non-zero group.
  # patient_dfn, when the column is present and non-blank, must be digits.
  # Other optional columns are stripped pass-through (blank or absent is
  # nil). Columns are looked up by stripped header name, not by position.
  #
  # A header that omits a required column raises ArgumentError naming only
  # the missing column names. Duplicate header names after the strip raise
  # ArgumentError. Names are compared ignoring case. The message is
  # "duplicate header column: <names>" when at least one duplicated name
  # is a required or optional column, and `<names>` lists only those known
  # names, each the lowercase known name. When none of the duplicated
  # names is a known column, the message is exactly "duplicate header
  # column". Input with no header line raises ArgumentError with a fixed
  # message. Nothing from the input is placed in a reject reason, an
  # exception message, or a log line. This normalizer does not log.
  #
  # Required columns: document_number, vendor_name, procedure_code,
  # service_date, paid_amount.
  # Optional columns: patient_dfn, place_of_service, modifiers, drg, apc,
  # facility_zip.
  #
  # A totals line is one whose first stripped cell matches GRAND TOTAL,
  # SUBTOTAL, or TOTAL. It is skipped (`:totals`) only when every cell
  # other than the first and the paid_amount column is blank after the
  # strip. Otherwise it is rejected with reason "totals line carries row
  # data".
  module ChsTrdNormalizer
    REQUIRED_COLUMNS = %w[
      document_number vendor_name procedure_code service_date paid_amount
    ].freeze

    OPTIONAL_COLUMNS = %w[
      patient_dfn place_of_service modifiers drg apc facility_zip
    ].freeze

    KNOWN_COLUMNS = (REQUIRED_COLUMNS + OPTIONAL_COLUMNS).freeze

    # Required column names as tokens. NOENCODING so the match runs on raw
    # bytes, including invalid UTF-8. A token is not adjacent to an ASCII
    # letter, digit, or underscore.
    HEADER_LIKE_ALTERNATION = REQUIRED_COLUMNS.map { |name| Regexp.escape(name) }.join("|").freeze
    HEADER_LIKE_PATTERN = Regexp.new(
      "(?<![A-Za-z0-9_])(?:#{HEADER_LIKE_ALTERNATION})(?![A-Za-z0-9_])".b,
      Regexp::IGNORECASE | Regexp::NOENCODING
    ).freeze

    PASS_THROUGH_COLUMNS = (OPTIONAL_COLUMNS - %w[patient_dfn]).freeze

    BOM = "\xEF\xBB\xBF".b
    NEWLINE = "\n".b
    CARRIAGE_RETURN = "\r".b

    NO_HEADER_MESSAGE = "CHS TRD CSV has no header row"
    DUPLICATE_HEADER_MESSAGE = "duplicate header column"
    CONFLICTING_HEADER_PREFIX = "CHS TRD CSV has a conflicting header row at line "

    PRESS_CONTINUE_PATTERN = /press (return|enter) to continue/i
    PAGE_BANNER_PATTERN = /\bPAGE\s+\d+\s*\z/i
    # Unicode number. Fullwidth and Arabic-Indic digits count here.
    # PAGE_BANNER_PATTERN above keeps ASCII \d for the PAGE n token.
    DIGIT_PATTERN = /\p{N}/
    TOTALS_PATTERN = /\A(GRAND\s+TOTAL|SUBTOTAL|TOTAL)\b/i
    PROCEDURE_CODE_PATTERN = /\A[0-9A-Za-z]{5}\z/
    SERVICE_DATE_PATTERN = /\A\d{4}-\d{2}-\d{2}\z/
    PATIENT_DFN_PATTERN = /\A\d+\z/
    PAID_AMOUNT_PATTERN = /\A\$?(?:[1-9]\d{0,2}(?:,\d{3})+|\d+)(?:\.\d{1,2})?\z/
    BLANK_LINE_PATTERN = /\A\s*\z/
    CELL_EDGE_PATTERN = /\A[[:space:]\p{Cf}\p{Default_Ignorable_Code_Point}]+|[[:space:]\p{Cf}\p{Default_Ignorable_Code_Point}]+\z/
    TEXT_PRESENCE_PATTERN = /[\p{L}\p{N}]/
    # Used after the leading form-feed run is removed, so a remaining form
    # feed matches. Tab, LF, and CR do not. C1 uses \u escapes so this
    # pattern's encoding matches a decoded UTF-8 line.
    CONTROL_CHARACTER_PATTERN = /[\x00-\x08\x0B\f\x0E-\x1F\x7F\u0080-\u009F]/

    def self.normalize(input)
      state = fresh_state
      each_physical_line(read_bytes(input)) do |line_number, raw|
        dispatch_line(state, line_number, raw)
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
        yield index + 1, line.delete_suffix(CARRIAGE_RETURN)
      end
    end
    private_class_method :each_physical_line

    def self.decode_line(line)
      text = line.dup.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : :invalid_encoding
    end
    private_class_method :decode_line

    def self.dispatch_line(state, line_number, raw)
      if raw_header_like?(state, raw)
        dispatch_raw_header(state, line_number, raw)
      else
        dispatch_gated_line(state, line_number, raw)
      end
    end
    private_class_method :dispatch_line

    def self.raw_header_like?(state, raw)
      return false if state[:header].nil?

      raw.match?(HEADER_LIKE_PATTERN)
    end
    private_class_method :raw_header_like?

    def self.dispatch_raw_header(state, line_number, raw)
      return skip_line(state, line_number, :header) if repeated_header_line?(state, raw)

      raise ArgumentError, conflicting_header_message(line_number)
    end
    private_class_method :dispatch_raw_header

    # Encoding, carriage return, control character, then blank or banner.
    # CSV parse is the next gate, in repeated_header_line?.
    def self.passes_line_gates?(text)
      return false if text == :invalid_encoding
      return false if text.include?("\r")
      return false if control_character?(text)

      preamble_kind(text).nil?
    end
    private_class_method :passes_line_gates?

    def self.repeated_header_line?(state, raw)
      text = decode_line(raw)
      return false unless passes_line_gates?(text)

      cells = parse_cells(text)
      return false if cells.nil?

      repeated_header?(state, cells)
    end
    private_class_method :repeated_header_line?

    def self.dispatch_gated_line(state, line_number, raw)
      text = decode_line(raw)
      return reject_line(state, line_number, "invalid encoding") if text == :invalid_encoding
      return reject_line(state, line_number, "embedded carriage return") if text.include?("\r")
      return reject_line(state, line_number, "control character in line") if control_character?(text)

      kind = preamble_kind(text)
      return skip_line(state, line_number, kind) if kind

      cells = parse_cells(text)
      return reject_line(state, line_number, "malformed CSV line") if cells.nil?

      route_parsed_line(state, line_number, text, cells)
    end
    private_class_method :dispatch_gated_line

    def self.control_character?(text)
      without_leading_form_feeds(text).match?(CONTROL_CHARACTER_PATTERN)
    end
    private_class_method :control_character?

    def self.without_leading_form_feeds(text)
      text.sub(/\A\f+/, "")
    end
    private_class_method :without_leading_form_feeds

    def self.preamble_kind(text)
      body = without_leading_form_feeds(text)
      return :blank if body.match?(BLANK_LINE_PATTERN)
      return :banner if banner?(body)

      nil
    end
    private_class_method :preamble_kind

    def self.banner?(text)
      return false if text.include?(",")

      press_continue_banner?(text) || trailing_page_banner?(text)
    end
    private_class_method :banner?

    def self.press_continue_banner?(text)
      text.match?(PRESS_CONTINUE_PATTERN) && !text.match?(DIGIT_PATTERN)
    end
    private_class_method :press_continue_banner?

    def self.trailing_page_banner?(text)
      return false unless text.match?(PAGE_BANNER_PATTERN)

      !text.sub(PAGE_BANNER_PATTERN, "").match?(DIGIT_PATTERN)
    end
    private_class_method :trailing_page_banner?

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
      names = cells.map { |cell| cell_text(cell) }
      duplicated = duplicated_header_names(names)
      raise ArgumentError, duplicate_header_message(duplicated) if duplicated.any?

      missing = REQUIRED_COLUMNS - names
      raise ArgumentError, missing_columns_message(missing) if missing.any?

      state[:header] = names
      state[:header_key] = names.map(&:downcase)
      state[:columns] = index_columns(names)
    end
    private_class_method :take_header

    def self.duplicated_header_names(names)
      folded = names.map(&:downcase)
      counts = folded.tally
      folded.uniq.select { |name| counts[name] > 1 }
    end
    private_class_method :duplicated_header_names

    # `duplicated` is downcased header text. Only KNOWN_COLUMNS are interpolated.
    def self.duplicate_header_message(duplicated)
      known = duplicated.select { |name| KNOWN_COLUMNS.include?(name) }
      return DUPLICATE_HEADER_MESSAGE if known.empty?

      "#{DUPLICATE_HEADER_MESSAGE}: #{known.join(', ')}"
    end
    private_class_method :duplicate_header_message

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
      body = without_leading_form_feeds(text)
      if repeated_header?(state, cells)
        skip_line(state, line_number, :header)
      elsif conflicting_header?(cells)
        raise ArgumentError, conflicting_header_message(line_number)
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
      cells.map { |cell| cell_text(cell).downcase } == state[:header_key]
    end
    private_class_method :repeated_header?

    def self.conflicting_header?(cells)
      cells.any? { |cell| REQUIRED_COLUMNS.include?(cell_text(cell).downcase) }
    end
    private_class_method :conflicting_header?

    # Line number only. Cell text is never interpolated.
    def self.conflicting_header_message(line_number)
      "#{CONFLICTING_HEADER_PREFIX}#{line_number}"
    end
    private_class_method :conflicting_header_message

    def self.totals_line?(cells)
      cell_text(cells[0]).match?(TOTALS_PATTERN)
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
      paid_index = columns["paid_amount"]
      cells.each_with_index.all? do |cell, index|
        index.zero? || index == paid_index || cell_text(cell).empty?
      end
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
      return "missing required field: document_number" if present_required_text(columns, cells, "document_number").nil?
      return "missing required field: vendor_name" if present_required_text(columns, cells, "vendor_name").nil?
      return "malformed procedure_code" if procedure_code(columns, cells).nil?
      return "malformed service_date" if service_date(columns, cells).nil?
      return "malformed paid_amount" if paid_amount_cents(columns, cells).nil?
      return "malformed patient_dfn" unless patient_dfn_valid?(columns, cells)

      nil
    end
    private_class_method :row_rejection_reason

    def self.cell_text(cell)
      cell.to_s.gsub(CELL_EDGE_PATTERN, "")
    end
    private_class_method :cell_text

    def self.present_string(columns, cells, name)
      index = columns[name]
      return nil if index.nil?

      value = cell_text(cells[index])
      value.empty? ? nil : value
    end
    private_class_method :present_string

    # document_number and vendor_name only. Empty-after-strip still applies
    # first; a remaining value with no letter or number is missing too.
    def self.present_required_text(columns, cells, name)
      value = present_string(columns, cells, name)
      return nil if value.nil? || !value.match?(TEXT_PRESENCE_PATTERN)

      value
    end
    private_class_method :present_required_text

    def self.procedure_code(columns, cells)
      code = present_string(columns, cells, "procedure_code")
      return nil if code.nil? || !code.match?(PROCEDURE_CODE_PATTERN)

      code.upcase(:ascii)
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
        document_number: present_required_text(columns, cells, "document_number"),
        patient_dfn: present_string(columns, cells, "patient_dfn"),
        vendor_name: present_required_text(columns, cells, "vendor_name"),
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
