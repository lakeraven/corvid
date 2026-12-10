# frozen_string_literal: true

require "bigdecimal"
require "date"

require_relative "eligibility_response"

module Corvid
  module Rcm
    # Minimal reader for the X12 271 Eligibility Benefit Response (005010X279A1).
    #
    # A fixture reader: enough of the real syntax to decide coverage from a
    # 271. 270 generation and live transport are out of scope. One ST/SE
    # transaction per file; a second SE is a parse error. The ST/SE segment
    # count is checked, and SE02 must equal ST02. A segment that belongs
    # inside the transaction but sits outside ST/SE is refused, because SE01
    # does not cover it. Input that is not valid UTF-8 is a parse error.
    #
    # At most one leading UTF-8 BOM is stripped, then leading ASCII
    # whitespace (space, tab, CR, LF). The remainder must start with ISA or
    # ST; anything else is a parse error. When an ISA is present it is read
    # positionally from that remainder, before segments are split, so a BOM
    # cannot hide it. The element separator (ISA's 4th character) must be
    # `*`, ISA11 must be `^`, and the segment terminator (the character
    # after ISA16) must be `~`. Any other value is a parse error.
    #
    # The requested service type is stripped, then matched to
    # REQUESTED_SERVICE_TYPE: one or two characters, each an uppercase
    # letter or a digit. Anything else is a parse error.
    #
    # Inside ST/SE the segment ID is element 0, compared exactly: it is not
    # stripped and not case-folded. The allowed IDs are ST, SE, BHT, HL, TRN,
    # NM1, N3, N4, PER, PRV, DMG, INS, HI, DTP, REF, AAA, EB, HSD, MSG, III,
    # LS, LE, and MPI. Any other ID is a parse error.
    #
    # A parse error names the segment kind or the element position. It does
    # not repeat input content: not a segment ID taken from the file unless
    # that ID is one of this reader's known IDs, and not an element value,
    # an amount, or a date.
    #
    # Eligibility fails closed. `active` is true only for an explicit EB01
    # `1` when the date of service sits inside every stated coverage window,
    # and no applicable EB01 `I`, `V`, `U`, or `E` is present. Those
    # restricting rows use the same applicability as a status row (blank
    # EB03, the requested code, or `30`) and yield
    # `:service_type_not_confirmed`. Plan (291 as RD8, 346 begin, 347 end),
    # eligibility (307 as RD8, 356 begin, 357 end), and policy (539
    # effective, 540 expiration) each bound coverage. A begin with no end
    # covers every date of service on or after the begin. `coverage_start`
    # and `coverage_end` are that narrowest window: the latest begin and the
    # earliest end. `active` is false only for an applicable EB01 `6` with
    # no counted date, or with counted dates that exclude the date of
    # service. An applicable EB01 `6` whose counted dates still cover the
    # date of service (it lies inside every stated window, and at least one
    # date is stated) is undetermined `:conflicting_status`. Anything else
    # is undetermined (`active` nil) with a reason: no applicable status,
    # any AAA, a pending EB01 (5, 7, or 8), conflicting status rows, dates
    # that cannot be confirmed, a date of service outside the stated
    # windows, no subscriber, an unrecognized date qualifier, a service type
    # the 271 does not confirm, or more than one subscriber. A non-active
    # answer carries no amounts.
    #
    # A DTP counts only after `NM1*IL` and before the first EB, or after an
    # applicable status EB and before the next EB. A DTP on an other-payer
    # `EB*R`, on a status EB for another service type, or on a benefit row
    # does not confirm coverage. Qualifiers 472, 636, 102, 318, and 382 are
    # ignored. Any other qualifier is `:unrecognized_date`. RD8 is valid only
    # on 291 and 307; anywhere else it is a parse error. A D8 value must be
    # eight digits, and an RD8 value eight digits, a hyphen, and eight digits.
    #
    # EB01 `2`, `3`, and `4` (capitated active) are not read as active in this
    # slice and yield `:no_status` (fail closed).
    #
    # One subscriber per answer. More than one `NM1*IL`, or any dependent
    # loop (an `NM1*03`, or an `HL` whose HL03 is `23`), is undetermined with
    # reason `:ambiguous_subscriber`. An `INS` is the subscriber only when
    # INS01 is `Y` and INS02 is `18` (self). INS01 `N`, an INS02 other than
    # `18`, or any other INS value is `:ambiguous_subscriber`. No `NM1*IL`,
    # or a blank NM109, is `:no_subscriber`. An AAA still takes precedence.
    #
    # NM1*IL contributes element 09, the member identifier. The person's name
    # elements are never stored. Dependent names are never stored either. An
    # organization NM1*PR that follows EB*R (entity type 2) may contribute
    # its organization name; a person's name on an NM1 is not kept.
    #
    # EB positions: EB01 info code, EB02 coverage level, EB03 service types
    # split on `^`, EB04 insurance type, EB05 plan description, EB06 time
    # period, EB07 amount, EB08 percent as a decimal fraction, EB12
    # in-network indicator. `insurance_types` come from applicable EB01 `1`
    # rows only.
    class Edi271Reader
      class ParseError < StandardError; end

      SEGMENT_TERMINATOR = "~"
      ELEMENT_SEPARATOR = "*"
      REPETITION_SEPARATOR = "^"

      # Byte offsets from the "I" of a fixed-width ISA, read before splitting.
      # 3 is the element separator, 82 is ISA11, 105 is the character after
      # ISA16 (the segment terminator).
      ISA_ID = "ISA"
      ISA_ELEMENT_SEPARATOR_OFFSET = 3
      ISA_REPETITION_SEPARATOR_OFFSET = 82
      ISA_TERMINATOR_OFFSET = 105
      ISA_HEADER_LENGTH = ISA_TERMINATOR_OFFSET + 1
      ISA_LEADING_BYTES = [ " ".ord, "\t".ord, "\r".ord ].freeze
      ISA_BOUNDARY_BYTES = [ "~".ord, "\n".ord ].freeze
      # Removed before the ISA check. At most one BOM, then space, tab, CR, LF.
      UTF8_BOM = "\uFEFF"
      LEADING_ASCII_WHITESPACE = /\A[ \t\r\n]+/

      # Segment IDs allowed inside ST/SE. Element 0 is compared exactly, not
      # stripped and not case-folded. ST and SE bound the transaction; every
      # other ID here belongs inside it, so one that sits outside is refused
      # because SE01 does not cover it.
      ALLOWED_SEGMENT_IDS = %w[
        ST SE BHT HL TRN NM1 N3 N4 PER PRV DMG INS HI
        DTP REF AAA EB HSD MSG III LS LE MPI
      ].freeze
      TRANSACTION_BOUNDARY_IDS = %w[ST SE].freeze
      TRANSACTION_SEGMENTS = (ALLOWED_SEGMENT_IDS - TRANSACTION_BOUNDARY_IDS).freeze

      TRANSACTION_SET = "271"
      HEALTH_PLAN_COVERAGE = "30"
      ACTIVE_COVERAGE = "1"
      INACTIVE_COVERAGE = "6"
      PENDING_COVERAGE = %w[5 7 8].freeze
      # EB01 2, 3, and 4 (capitated active) are omitted. This slice does not
      # read them as active, so they yield :no_status.
      STATUS_CODES = %w[1 5 6 7 8].freeze
      OTHER_PAYER_CODE = "R"
      SUBSCRIBER_CODE = "IL"
      SUBSCRIBER_INDICATOR = "Y"
      SELF_RELATIONSHIP = "18"
      DEPENDENT_CODE = "03"
      DEPENDENT_LEVEL = "23"
      PAYER_CODE = "PR"
      NON_PERSON = "2"
      GROUP_QUALIFIER = "6P"
      INDIVIDUAL = "IND"

      # Plan, eligibility, and policy each bound coverage. RD8 is a range and
      # is legal only on 291 and 307. The others are a single D8 bound.
      RANGE_QUALIFIERS = %w[291 307].freeze
      BEGIN_QUALIFIERS = %w[346 356 539].freeze
      END_QUALIFIERS = %w[347 357 540].freeze
      COVERAGE_QUALIFIERS = (RANGE_QUALIFIERS + BEGIN_QUALIFIERS + END_QUALIFIERS).freeze
      # Present on a 271, and not a coverage bound. Any qualifier outside
      # this list and COVERAGE_QUALIFIERS is :unrecognized_date.
      IGNORED_DATE_QUALIFIERS = %w[472 636 102 318 382].freeze
      # EB01 values that mean the requested service type was not confirmed.
      # They block with the same applicability as a status row.
      SERVICE_TYPE_BLOCK_CODES = %w[I V U E].freeze
      DATE_FORMAT = "D8"
      RANGE_FORMAT = "RD8"
      D8_PATTERN = /\A\d{8}\z/
      RD8_PATTERN = /\A\d{8}-\d{8}\z/
      # After stripping: one or two uppercase letters or digits. Shared with
      # MockAdapter#check_eligibility so the pattern lives in one place.
      REQUESTED_SERVICE_TYPE = /\A[A-Z0-9]{1,2}\z/

      # EB01 codes that carry a top-level amount or percent, and which EB
      # element holds that number.
      BENEFIT_FIELDS = {
        "B" => :amount,
        "C" => :amount,
        "G" => :amount,
        "A" => :percent
      }.freeze

      TOP_LEVEL_ATTRIBUTES = {
        "B" => :copay,
        "C" => :deductible,
        "A" => :coinsurance,
        "G" => :oop_max
      }.freeze

      AAA_REASONS = {
        "42" => :payer_unavailable,
        "72" => :invalid_member_id,
        "75" => :subscriber_not_found
      }.freeze

      def self.read(path, service_type_code:, date_of_service:)
        new(File.read(path)).parse(service_type_code: service_type_code, date_of_service: date_of_service)
      end

      # Blank and any other value that is not one or two uppercase letters
      # or digits is not a requested service type.
      def self.requested_service_type?(value)
        REQUESTED_SERVICE_TYPE.match?(value.to_s.strip)
      end

      def initialize(source)
        @source = utf8_source(source)
      end

      def parse(service_type_code:, date_of_service:)
        source = envelope_source(@source)
        assert_isa_delimiters!(source)
        requested = normalize_service_type(service_type_code)
        dos = normalize_date_of_service(date_of_service)
        state = collect(split_segments(source), requested)
        build_response(state, requested, dos)
      end

      private

      def normalize_service_type(value)
        code = value.to_s.strip
        return code if self.class.requested_service_type?(code)

        raise ParseError, service_type_parse_error(code)
      end

      def service_type_parse_error(code)
        return "service type code is blank" if code.empty?

        "requested service type is not a service type code"
      end

      def normalize_date_of_service(value)
        raise ParseError, "date of service is not a date" unless value.is_a?(Date) || value.is_a?(Time)

        value.to_date
      end

      def collect(segments, requested)
        raise ParseError, "no segments found" if segments.empty?

        state = empty_state
        envelope = { st_position: nil, se_position: nil, se_count: nil }
        first_st = segments.index { |elements| elements[0] == "ST" }

        segments.each_with_index do |elements, position|
          assert_segment_allowed!(elements, position, envelope, first_st)
          consume(state, envelope, elements, position, requested)
        end

        assert_envelope!(envelope)
        state
      end

      def empty_state
        {
          member_ids: [],
          subscriber_count: 0,
          dependent_loop: false,
          group_numbers: [],
          starts: [],
          ends: [],
          aaa_reasons: [],
          benefits: [],
          other_payers: [],
          other_payer_open: false,
          seen_subscriber: false,
          before_first_eb: false,
          status_date_open: false,
          unrecognized_date: false,
          service_type_blocked: false,
          ins_ambiguous: false
        }
      end

      def outside_transaction?(position, envelope, first_st)
        return true if envelope[:se_position]
        return true if first_st && position < first_st

        false
      end

      def assert_segment_allowed!(elements, position, envelope, first_st)
        segment_id = elements[0]
        if transaction_open?(position, envelope, first_st)
          return if ALLOWED_SEGMENT_IDS.include?(segment_id)

          raise ParseError, "an unknown segment ID inside the transaction"
        end

        return unless outside_transaction?(position, envelope, first_st)
        return unless TRANSACTION_SEGMENTS.include?(segment_id)

        raise ParseError, "#{segment_id} segment outside the ST/SE transaction"
      end

      def transaction_open?(position, envelope, first_st)
        first_st && !outside_transaction?(position, envelope, first_st)
      end

      def consume(state, envelope, elements, position, requested)
        case elements[0]
        when "ST"
          consume_st(envelope, elements, position)
        when "SE"
          consume_se(envelope, elements, position)
        when "INS"
          consume_ins(state, elements)
        when "EB"
          consume_eb(state, elements, requested)
        when "NM1"
          consume_nm1(state, elements)
        when "HL"
          consume_hl(state, elements)
        when "REF"
          consume_ref(state, elements)
        when "DTP"
          consume_dtp(state, elements)
        when "AAA"
          consume_aaa(state, elements)
        end
      end

      def consume_st(envelope, elements, position)
        raise ParseError, "more than one ST transaction in the file; only one is supported" if envelope[:st_position]
        raise ParseError, "ST01 is not #{TRANSACTION_SET}" unless elements[1] == TRANSACTION_SET

        envelope[:st_position] = position
        envelope[:st_control] = elements[2].to_s
      end

      def consume_se(envelope, elements, position)
        raise ParseError, "SE trailer before the ST header" unless envelope[:st_position]
        raise ParseError, "more than one SE transaction trailer" if envelope[:se_position]

        envelope[:se_position] = position
        envelope[:se_count] = elements[1]
        envelope[:se_control] = elements[2].to_s
      end

      # Only INS*Y*18 is the subscriber. Anything else, including INS01 N and
      # an INS02 other than 18, leaves the subscriber ambiguous.
      def consume_ins(state, elements)
        return if elements[1] == SUBSCRIBER_INDICATOR && elements[2] == SELF_RELATIONSHIP

        state[:ins_ambiguous] = true
      end

      # SE01 counts the segments from ST through SE inclusive. SE02 is the
      # same control number ST02 carried.
      def assert_envelope!(envelope)
        raise ParseError, "missing ST transaction header" unless envelope[:st_position]
        raise ParseError, "missing SE transaction trailer; the file is truncated" unless envelope[:se_position]

        assert_control_numbers!(envelope)
        assert_segment_count!(envelope)
      end

      def assert_segment_count!(envelope)
        actual = envelope[:se_position] - envelope[:st_position] + 1
        return if envelope[:se_count].to_s.strip == actual.to_s

        raise ParseError, "SE01 does not match the transaction segment count"
      end

      def assert_control_numbers!(envelope)
        st_control = envelope[:st_control].to_s
        se_control = envelope[:se_control].to_s
        return if !st_control.empty? && st_control == se_control

        raise ParseError, "SE02 does not match ST02"
      end

      def consume_eb(state, elements, requested)
        row = parse_eb(elements)
        state[:benefits] << row
        note_benefit_context(state, row, requested)
      end

      def note_benefit_context(state, row, requested)
        state[:before_first_eb] = false
        state[:status_date_open] = status_date_zone?(row, requested)
        note_other_payer(state, row, requested)
        note_service_type_block(state, row, requested)
      end

      # Dates that follow this EB count only when it is a status row for the
      # requested service (blank EB03, the requested code, or 30).
      def status_date_zone?(row, requested)
        STATUS_CODES.include?(row[:info_code]) && applicable?(row[:service_types], requested)
      end

      def note_other_payer(state, row, requested)
        if row[:info_code] == OTHER_PAYER_CODE && applicable?(row[:service_types], requested)
          state[:other_payers] << { insurance_type: row[:insurance_type], name: nil, identifier: nil }
          state[:other_payer_open] = true
        else
          state[:other_payer_open] = false
        end
      end

      # Blank EB03, the requested code, or 30. Same applicability as a status row.
      def note_service_type_block(state, row, requested)
        return unless SERVICE_TYPE_BLOCK_CODES.include?(row[:info_code])
        return unless applicable?(row[:service_types], requested)

        state[:service_type_blocked] = true
      end

      def parse_eb(elements)
        {
          info_code: text_or_nil(elements[1]),
          coverage_level: text_or_nil(elements[2]),
          service_types: service_type_list(elements[3]),
          insurance_type: text_or_nil(elements[4]),
          plan_description: text_or_nil(elements[5]),
          time_period: text_or_nil(elements[6]),
          amount: decimal(elements[7], "EB07"),
          percent: decimal(elements[8], "EB08"),
          in_network: text_or_nil(elements[12])
        }
      end

      def service_type_list(value)
        value.to_s.split(REPETITION_SEPARATOR).map(&:strip).reject(&:empty?)
      end

      # Status, restricting, and other-payer rows apply when EB03 is blank,
      # lists the requested service type, or lists health-benefit plan coverage (30).
      def applicable?(service_types, requested)
        service_types.empty? || service_types.include?(requested) || service_types.include?(HEALTH_PLAN_COVERAGE)
      end

      def consume_nm1(state, elements)
        case elements[1]
        when SUBSCRIBER_CODE
          record_subscriber(state, elements)
        when DEPENDENT_CODE
          # A dependent loop. Name elements are never stored.
          state[:dependent_loop] = true
        when PAYER_CODE
          attach_other_payer(state, elements) if state[:other_payer_open]
        end
      end

      # Element 09 only. Elements 03-07 are a person's name and are dropped.
      # A new subscriber loop opens the subscriber-level date zone, which
      # closes at the next EB.
      def record_subscriber(state, elements)
        state[:subscriber_count] += 1
        state[:seen_subscriber] = true
        state[:before_first_eb] = true
        state[:status_date_open] = false
        member_id = text_or_nil(elements[9])
        state[:member_ids] << member_id if member_id
      end

      # HL03 23 is the dependent hierarchical level.
      def consume_hl(state, elements)
        state[:dependent_loop] = true if elements[3] == DEPENDENT_LEVEL
      end

      def attach_other_payer(state, elements)
        payer = state[:other_payers].last
        return unless payer

        payer[:name] = text_or_nil(elements[3]) if elements[2] == NON_PERSON
        payer[:identifier] = text_or_nil(elements[9])
        state[:other_payer_open] = false
      end

      def consume_ref(state, elements)
        return unless elements[1] == GROUP_QUALIFIER

        group_number = text_or_nil(elements[2])
        state[:group_numbers] << group_number if group_number
      end

      def consume_dtp(state, elements)
        qualifier = elements[1].to_s
        format = elements[2].to_s
        raw = elements[3].to_s.strip
        refuse_misplaced_range!(qualifier, format)
        start_on, end_on = date_bounds(qualifier, format, raw)
        apply_date_bounds(state, qualifier, start_on, end_on)
      end

      def refuse_misplaced_range!(qualifier, format)
        return unless format == RANGE_FORMAT
        return if RANGE_QUALIFIERS.include?(qualifier)

        raise ParseError, "RD8 is only valid for DTP qualifiers 291 and 307"
      end

      def date_bounds(qualifier, format, raw)
        if RANGE_QUALIFIERS.include?(qualifier)
          range_dates(format, raw)
        elsif BEGIN_QUALIFIERS.include?(qualifier)
          [ single_date(format, raw), nil ]
        elsif END_QUALIFIERS.include?(qualifier)
          [ nil, single_date(format, raw) ]
        else
          single_date(format, raw)
          [ nil, nil ]
        end
      end

      def single_date(format, raw)
        raise ParseError, "DTP date qualifier requires D8" unless format == DATE_FORMAT
        raise ParseError, "DTP03 is not a D8 date" unless D8_PATTERN.match?(raw)

        parse_x12_date(raw)
      end

      def range_dates(format, raw)
        raise ParseError, "DTP range qualifier requires RD8" unless format == RANGE_FORMAT
        raise ParseError, "DTP03 is not an RD8 date range" unless RD8_PATTERN.match?(raw)

        start_raw, end_raw = raw.split("-", 2)
        start_on = parse_x12_date(start_raw)
        end_on = parse_x12_date(end_raw)
        raise ParseError, "DTP03 range ends before it starts" if end_on < start_on

        [ start_on, end_on ]
      end

      def apply_date_bounds(state, qualifier, start_on, end_on)
        return if IGNORED_DATE_QUALIFIERS.include?(qualifier)

        unless COVERAGE_QUALIFIERS.include?(qualifier)
          state[:unrecognized_date] = true
          return
        end
        return unless counting_date?(state)

        state[:starts] << start_on if start_on
        state[:ends] << end_on if end_on
      end

      # Subscriber level (after NM1*IL, before the first EB) or the open
      # status-EB zone (after an applicable status EB, before the next EB).
      def counting_date?(state)
        state[:seen_subscriber] && (state[:before_first_eb] || state[:status_date_open])
      end

      def consume_aaa(state, elements)
        state[:aaa_reasons] << aaa_reason_for(elements[3])
      end

      def aaa_reason_for(code)
        AAA_REASONS.fetch(code.to_s, :request_rejected)
      end

      def build_response(state, requested, dos)
        window = coverage_window(state[:starts], state[:ends])
        active, determination, reason = decide(state, requested, dos)
        amounts = top_level_amounts(state[:benefits], requested, active)
        rows = applicable_rows(state, requested)

        EligibilityResponse.new(
          active: active,
          determination: determination,
          reason: reason,
          plan_name: plan_name_from(status_rows(rows)),
          group_number: sole(state[:group_numbers]),
          member_identifier: sole(state[:member_ids]),
          coverage_start: window[:start],
          coverage_end: window[:end],
          insurance_types: insurance_types_for(rows),
          copay: amounts[:copay],
          deductible: amounts[:deductible],
          coinsurance: amounts[:coinsurance],
          oop_max: amounts[:oop_max],
          benefits: state[:benefits],
          service_type_details: service_type_details_for(state[:benefits]),
          other_payers: state[:other_payers].map { |payer| export_other_payer(payer) }
        )
      end

      def decide(state, requested, dos)
        if state[:aaa_reasons].any?
          return [ nil, :could_not_determine, state[:aaa_reasons].first ]
        end
        return undetermined(:ambiguous_subscriber) if ambiguous_subscriber?(state)
        return undetermined(:no_subscriber) if no_subscriber?(state)
        return undetermined(:unrecognized_date) if state[:unrecognized_date]

        codes = status_codes(status_rows(applicable_rows(state, requested)))
        determination_for(codes, state[:starts], state[:ends], dos, state[:service_type_blocked])
      end

      def ambiguous_subscriber?(state)
        state[:subscriber_count] > 1 || state[:dependent_loop] || state[:ins_ambiguous]
      end

      # No NM1*IL, or an NM1*IL whose NM109 is blank. More than one subscriber
      # is :ambiguous_subscriber and is decided before this.
      def no_subscriber?(state)
        state[:subscriber_count].zero? || state[:member_ids].empty?
      end

      def applicable_rows(state, requested)
        state[:benefits].select { |row| applicable?(row[:service_types], requested) }
      end

      def status_rows(rows)
        rows.select { |row| STATUS_CODES.include?(row[:info_code]) }
      end

      def status_codes(rows)
        rows.map { |row| row[:info_code] }.uniq
      end

      def determination_for(codes, starts, ends, dos, service_type_blocked)
        return undetermined(:conflicting_status) if conflicting_status?(codes)
        return undetermined(:pending_investigation) if PENDING_COVERAGE.intersect?(codes)
        return undetermined(:service_type_not_confirmed) if service_type_blocked
        return undetermined(:no_status) if codes.empty?
        return inactive_decision(starts, ends, dos) if codes.include?(INACTIVE_COVERAGE)

        active_decision(starts, ends, dos)
      end

      def conflicting_status?(codes)
        active_status = codes.include?(ACTIVE_COVERAGE)
        inactive_status = codes.include?(INACTIVE_COVERAGE)
        pending_status = PENDING_COVERAGE.intersect?(codes)
        (pending_status && (active_status || inactive_status)) || (active_status && inactive_status)
      end

      # Counted dates that still cover the date of service disagree with an
      # explicit inactive row. No dates, or dates that exclude it, stay inactive.
      def inactive_decision(starts, ends, dos)
        return [ false, :determined, nil ] unless counted_dates_cover?(starts, ends, dos)

        undetermined(:conflicting_status)
      end

      def counted_dates_cover?(starts, ends, dos)
        return false if starts.empty? && ends.empty?

        !bound_excludes_dos?(starts, ends, dos)
      end

      def active_decision(starts, ends, dos)
        if bound_excludes_dos?(starts, ends, dos)
          return undetermined(:date_of_service_outside_plan_dates)
        end
        return undetermined(:no_plan_dates) if starts.empty?

        [ true, :determined, nil ]
      end

      # Every stated begin and end is a bound. The date of service has to
      # satisfy all of them. A window with no begin cannot confirm coverage.
      def bound_excludes_dos?(starts, ends, dos)
        starts.any? { |start_on| dos < start_on } || ends.any? { |end_on| dos > end_on }
      end

      def undetermined(reason)
        [ nil, :could_not_determine, reason ]
      end

      # Latest begin and earliest end: the intersection of every stated window.
      def coverage_window(starts, ends)
        { start: starts.max, end: ends.min }
      end

      def plan_name_from(rows)
        rows.filter_map { |row| row[:plan_description] }.first
      end

      # Applicable EB01 `1` rows only. An other-payer or benefit row does not
      # make the answer dual eligible.
      def insurance_types_for(rows)
        rows.select { |row| row[:info_code] == ACTIVE_COVERAGE }
            .filter_map { |row| row[:insurance_type] }
            .uniq
      end

      def sole(values)
        unique = values.uniq
        unique.one? ? unique.first : nil
      end

      # Top-level amounts use the requested service type only, at coverage
      # level IND or blank. Two distinct numbers are ambiguous and yield nil.
      # An active answer keeps every EB row in `benefits`. EligibilityResponse
      # drops benefit rows and service-type amounts when the answer is not active.
      def top_level_amounts(rows, requested, active)
        return blank_amounts unless active == true

        benefit_values(rows, requested)
      end

      def blank_amounts
        { copay: nil, deductible: nil, coinsurance: nil, oop_max: nil }
      end

      def benefit_values(rows, service_type)
        TOP_LEVEL_ATTRIBUTES.each_with_object({}) do |(info_code, attribute), values|
          values[attribute] = resolve_amount(rows, service_type, info_code, BENEFIT_FIELDS.fetch(info_code))
        end
      end

      def resolve_amount(rows, service_type, info_code, field)
        matching = rows.select do |row|
          row[:info_code] == info_code && individual?(row) && row[:service_types].include?(service_type)
        end
        values = matching.map { |row| row[field] }.uniq
        values.one? ? values.first : nil
      end

      def individual?(row)
        level = row[:coverage_level]
        level.nil? || level == INDIVIDUAL
      end

      def service_type_details_for(rows)
        codes = rows.flat_map { |row| BENEFIT_FIELDS.key?(row[:info_code]) ? row[:service_types] : [] }.uniq
        codes.each_with_object({}) do |code, details|
          details[code] = benefit_values(rows, code)
        end
      end

      def export_other_payer(payer)
        exported = { insurance_type: payer[:insurance_type], name: payer[:name] }
        exported[:identifier] = payer[:identifier] if payer[:identifier]
        exported
      end

      def utf8_source(source)
        utf8 = source.to_s.dup
        utf8.force_encoding(Encoding::UTF_8)
        raise ParseError, "source is not valid UTF-8" unless utf8.valid_encoding?

        utf8
      end

      def envelope_source(source)
        stripped = strip_leading_envelope_bytes(source)
        assert_envelope_start!(stripped)
        stripped
      end

      def strip_leading_envelope_bytes(source)
        without_bom = source.delete_prefix(UTF8_BOM)
        without_bom.sub(LEADING_ASCII_WHITESPACE, "")
      end

      # A known transaction segment in front of ST is still a parse error.
      # The segment walk names it as outside the transaction, which is the
      # message callers already match. Anything else that is not ISA or ST
      # is refused here, before the ISA check, so a prefix cannot hide ISA.
      def assert_envelope_start!(source)
        segment_id = leading_segment_id(source)
        return if segment_id == ISA_ID || segment_id == "ST"
        return if TRANSACTION_SEGMENTS.include?(segment_id)

        raise ParseError, "interchange must start with ISA or ST"
      end

      def leading_segment_id(source)
        head = source.split(SEGMENT_TERMINATOR, 2).first.to_s
        head.split(ELEMENT_SEPARATOR, 2).first.to_s
      end

      def split_segments(source)
        source.split(SEGMENT_TERMINATOR).filter_map { |raw| segment_elements(raw) }
      end

      # Newlines after a terminator sit between segments. Element 0 is kept
      # verbatim, including a trailing space, so the allow-list sees the raw ID.
      def segment_elements(raw)
        segment = raw.sub(/\A[\r\n]+/, "").sub(/[\r\n]+\z/, "")
        return if segment.empty?

        elements = segment.split(ELEMENT_SEPARATOR, -1)
        elements.each_index.map { |index| index.zero? ? elements[index] : elements[index].strip }
      end

      def assert_isa_delimiters!(source)
        bytes = source.b
        isa_byte_offsets(bytes).each { |offset| assert_one_isa!(bytes, offset) }
      end

      def isa_byte_offsets(bytes)
        offsets = []
        from = 0
        while (index = bytes.index(ISA_ID, from))
          offsets << index if isa_at_boundary?(bytes, index)
          from = index + ISA_ID.length
        end
        offsets
      end

      def isa_at_boundary?(bytes, index)
        cursor = index - 1
        cursor -= 1 while cursor >= 0 && ISA_LEADING_BYTES.include?(bytes.getbyte(cursor))
        cursor.negative? || ISA_BOUNDARY_BYTES.include?(bytes.getbyte(cursor))
      end

      def assert_one_isa!(bytes, offset)
        header = bytes.byteslice(offset, ISA_HEADER_LENGTH)
        raise ParseError, "ISA segment is truncated" if header.nil? || header.bytesize < ISA_HEADER_LENGTH

        assert_isa_byte!(header, ISA_ELEMENT_SEPARATOR_OFFSET, ELEMENT_SEPARATOR, "element separator")
        assert_isa_byte!(header, ISA_REPETITION_SEPARATOR_OFFSET, REPETITION_SEPARATOR, "ISA11 repetition separator")
        assert_isa_byte!(header, ISA_TERMINATOR_OFFSET, SEGMENT_TERMINATOR, "segment terminator")
      end

      def assert_isa_byte!(header, offset, expected, name)
        return if header.getbyte(offset) == expected.ord

        raise ParseError, "ISA #{name} must be #{expected.inspect}"
      end

      def text_or_nil(value)
        text = value.to_s.strip
        text.empty? ? nil : text
      end

      def decimal(value, element)
        text = value.to_s.strip
        return nil if text.empty?

        amount = BigDecimal(text)
        raise ParseError, "#{element} is not a number" unless amount.finite?

        amount
      rescue ArgumentError
        raise ParseError, "#{element} is not a number"
      end

      def parse_x12_date(value)
        Date.strptime(value.to_s.strip, "%Y%m%d")
      rescue Date::Error
        raise ParseError, "DTP03 is not a CCYYMMDD date"
      end
    end
  end
end
