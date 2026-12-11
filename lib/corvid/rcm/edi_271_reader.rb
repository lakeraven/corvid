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
    # letter or a digit. Anything else is a parse error. A value that is
    # not String-compatible, or whose encoding is not valid ASCII-compatible
    # text (invalid UTF-8 bytes, or UTF-16LE), makes
    # `requested_service_type?` return false and makes `#parse` raise
    # ParseError. Neither path raises ArgumentError or Encoding::CompatibilityError,
    # and the message does not repeat the value.
    #
    # Inside ST/SE the segment ID is element 0, compared exactly: it is not
    # stripped and not case-folded. The allowed IDs are ST, SE, BHT, HL, TRN,
    # NM1, N3, N4, PER, PRV, DMG, INS, HI, DTP, REF, AAA, EB, HSD, MSG, III,
    # LS, LE, and MPI. Any other ID is a parse error.
    #
    # A parse error names the segment kind or the element position. It does
    # not repeat input content: not a segment ID taken from the file unless
    # that ID is one of this reader's known IDs, and not an element value,
    # an amount, or a date. `ParseError` never carries input content in its
    # message or its cause chain. Decimal and date parsing raise outside
    # the rescue that caught the library error, so `error.cause` is nil.
    # `#inspect` is the class only (`#<Corvid::Rcm::Edi271Reader>`) and
    # does not show the source.
    #
    # Eligibility fails closed. `active` is true only for an explicit EB01
    # `1` at coverage level IND or blank, when the date of service sits
    # inside every counted coverage bound and the deciding dates have both
    # a begin and an end, and no broad blocking row applies. A non-active
    # answer carries no amounts.
    #
    # Applicability is split. Broad: EB03 is blank, lists `30`, or lists
    # the requested code. Explicit: EB03 lists the requested code; when
    # the requested code is `30`, a blank EB03 or `30` is also explicit.
    # Broad rows block and open the status-date zone. Explicit status rows
    # alone decide active or inactive. Deciding rows are the explicit
    # status rows at coverage level IND or blank. `insurance_types`
    # (EB01 `1` only) and `plan_name` come from deciding rows only.
    #
    # Broad blocking, in order after the subscriber and date checks below:
    # conflicting status; pending EB01 `5`, `7`, or `8`
    # (`:pending_investigation`); restricting EB01 `I`, `V`, `U`, or `E`
    # (`:service_type_not_confirmed`); spend-down EB01 `Y`
    # (`:spend_down`); provider-restricted EB01 `N`
    # (`:provider_restricted`). Capitated EB01 `2`, `3`, and `4` are never
    # active. Capitated plus any other broad status code (`1`, `5`, `6`,
    # `7`, `8`) is `:conflicting_status`. Capitated alone, or no broad
    # status row, is `:no_status`. Conflict also includes active with
    # inactive, and pending with active or inactive. Every coverage level
    # counts toward a conflict.
    #
    # After blocking: broad status with no explicit status row is
    # `:service_type_not_listed`, and `missing_service_type` is the
    # requested code. Explicit status rows of which none is IND or blank
    # are `:coverage_level_not_individual`. Only the deciding rows decide
    # what follows.
    #
    # Coverage dates are tracked by owner. Subscriber-level dates are the
    # DTPs after `NM1*IL` and before the first EB. Dates in a status EB's
    # status-date zone belong to that EB's row. The zone is the span after
    # a broad status EB (`1`, `5`, `6`, `7`, `8`) and before the next EB.
    # Counted bounds are the subscriber-level dates plus every broad
    # status row's dates. `coverage_start` and `coverage_end` are the
    # narrowest window of those counted bounds: the latest begin and the
    # earliest end. When the answer is `:ambiguous_subscriber` or
    # `:no_subscriber`, both are nil.
    #
    # An active decision checks exclusion against every counted bound. A
    # bound that excludes the date of service is
    # `:date_of_service_outside_plan_dates`. Presence of a begin and an
    # end uses only subscriber-level dates plus the deciding rows' own
    # dates: no begin is `:no_plan_dates`; a begin with no end is
    # `:open_ended_coverage`; otherwise active.
    #
    # An inactive decision (explicit EB01 `6` at IND or blank) uses only
    # subscriber-level dates plus the deciding inactive rows' own dates.
    # None of those dates is `:no_plan_dates`. Dates that exclude the date
    # of service are determined inactive (`active` false). Dates that
    # still cover it are `:conflicting_status`. A begin with no end does
    # not exclude a date of service on or after that begin, so an inactive
    # row in that case still covers and conflicts.
    #
    # Checked in this order: AAA; ambiguous subscriber; no subscriber;
    # unrecognized date; conflicting status (including capitated);
    # pending; restricting I/V/U/E; spend-down Y; provider-restricted N;
    # capitated alone or no broad status; no explicit status; no IND or
    # blank explicit status; inactive decision; active decision.
    #
    # Plan (291 as RD8, 346 begin, 347 end), eligibility (307 as RD8, 356
    # begin, 357 end), and policy (539 effective, 540 expiration) each
    # bound coverage. A DTP on an other-payer `EB*R`, on a status EB for
    # another service type, or on a benefit row does not confirm coverage.
    #
    # A coverage DTP following a benefit row (EB01 `A`, `B`, `C`, or `G`),
    # until the next EB, belongs to that row only. It does not bound
    # `coverage_start`, `coverage_end`, or the determination. The row
    # window is tracked by benefit index, beside the export, so the
    # benefits shape is unchanged. If that row's own window excludes the
    # date of service, the row contributes nothing to top-level amounts or
    # to `service_type_details`. Qualifiers 472, 636, 102, 318, and 382 are
    # ignored. Any other qualifier is `:unrecognized_date`, including on a
    # benefit row. RD8 is valid only on 291 and 307; anywhere else it is a
    # parse error. A D8 value must be eight digits, and an RD8 value eight
    # digits, a hyphen, and eight digits.
    #
    # One subscriber per answer. An `NM1*IL` that arrives after any EB sets
    # a flag and is `:ambiguous_subscriber`, checked with the other
    # ambiguity checks. An EB with no `NM1*IL` at all stays
    # `:no_subscriber`. More than one `NM1*IL`, or any dependent loop (an
    # `NM1*03`, or an `HL` whose HL03 is `23`), is `:ambiguous_subscriber`.
    # An `INS` is the subscriber only when INS01 is `Y` and INS02 is `18`
    # (self). INS01 `N`, an INS02 other than `18`, or any other INS value
    # is `:ambiguous_subscriber`. No `NM1*IL`, or a blank NM109, is
    # `:no_subscriber`. An AAA still takes precedence.
    #
    # NM1*IL contributes element 09, the member identifier. The person's name
    # elements are never stored. Dependent names are never stored either. An
    # organization NM1*PR that follows EB*R (entity type 2) may contribute
    # its organization name; a person's name on an NM1 is not kept.
    #
    # EB positions: EB01 info code, EB02 coverage level, EB03 service types
    # split on `^`, EB04 insurance type, EB05 plan description, EB06 time
    # period, EB07 amount, EB08 percent as a decimal fraction, EB12
    # in-network indicator. `insurance_types` come from deciding rows with
    # EB01 `1` only.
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
      # EB01 1, 5, 6, 7, and 8 are status. 2, 3, and 4 are capitated: they
      # join conflict detection and never read as active. Alone they are
      # :no_status.
      STATUS_CODES = %w[1 5 6 7 8].freeze
      CAPITATED_CODES = %w[2 3 4].freeze
      SPEND_DOWN_CODE = "Y"
      PROVIDER_RESTRICTED_CODE = "N"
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

      # Blank, any other shape, and any value that is not readable as
      # ASCII-compatible text (invalid UTF-8, UTF-16LE) is not a requested
      # service type. This never raises.
      def self.requested_service_type?(value)
        code = service_type_text(value)
        return false if code.nil?

        REQUESTED_SERVICE_TYPE.match?(code)
      rescue ArgumentError, Encoding::CompatibilityError
        false
      end

      # Stripped text, or nil when the value cannot be read as
      # ASCII-compatible characters. Rescues so callers can fail closed.
      def self.service_type_text(value)
        text = value.to_s
        return unless text.encoding.ascii_compatible? && text.valid_encoding?

        text.strip
      rescue StandardError
        nil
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

      # The source can carry a member identifier. Inspect shows the class only.
      def inspect
        "#<#{self.class}>"
      end

      private

      def normalize_service_type(value)
        code = self.class.service_type_text(value)
        raise ParseError, "requested service type is not a service type code" if code.nil?
        return code if REQUESTED_SERVICE_TYPE.match?(code)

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
          subscriber_starts: [],
          subscriber_ends: [],
          aaa_reasons: [],
          benefits: [],
          other_payers: [],
          other_payer_open: false,
          seen_subscriber: false,
          before_first_eb: false,
          unrecognized_date: false,
          ins_ambiguous: false,
          seen_eb: false,
          late_subscriber: false,
          benefit_windows: [],
          status_windows: [],
          open_benefit_index: nil,
          open_status_index: nil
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
        state[:benefit_windows] << nil
        state[:status_windows] << nil
        state[:seen_eb] = true
        note_benefit_context(state, row, requested)
      end

      def note_benefit_context(state, row, requested)
        state[:before_first_eb] = false
        state[:open_benefit_index] = benefit_window_index(state, row)
        state[:open_status_index] = status_date_index(state, row, requested)
        note_other_payer(state, row, requested)
      end

      # Until the next EB, coverage dates on an amount row belong to that
      # row alone. Any other EB closes the zone.
      def benefit_window_index(state, row)
        return unless BENEFIT_FIELDS.key?(row[:info_code])

        state[:benefits].size - 1
      end

      # Dates that follow this EB belong to this row. Nil unless it is a
      # broad status row, so capitated, benefit, and blocking rows do not
      # take the dates.
      def status_date_index(state, row, requested)
        return unless status_date_zone?(row, requested)

        state[:benefits].size - 1
      end

      # Broad status row (blank EB03, the requested code, or 30).
      def status_date_zone?(row, requested)
        STATUS_CODES.include?(row[:info_code]) && broadly_applicable?(row[:service_types], requested)
      end

      def note_other_payer(state, row, requested)
        if row[:info_code] == OTHER_PAYER_CODE && broadly_applicable?(row[:service_types], requested)
          state[:other_payers] << { insurance_type: row[:insurance_type], name: nil, identifier: nil }
          state[:other_payer_open] = true
        else
          state[:other_payer_open] = false
        end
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

      # Broad: blank EB03, the requested code, or health-benefit plan
      # coverage (30). Used for blocking and for the status-date zone.
      def broadly_applicable?(service_types, requested)
        service_types.empty? || service_types.include?(requested) || service_types.include?(HEALTH_PLAN_COVERAGE)
      end

      # Explicit: EB03 lists the requested code. When the request is 30,
      # blank EB03 or 30 also counts. Among these, only IND or blank rows
      # decide active or inactive and supply plan name and insurance type.
      def explicitly_applicable?(service_types, requested)
        return true if service_types.include?(requested)
        return false unless requested == HEALTH_PLAN_COVERAGE

        service_types.empty? || service_types.include?(HEALTH_PLAN_COVERAGE)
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
        state[:late_subscriber] = true if state[:seen_eb]
        state[:seen_subscriber] = true
        state[:before_first_eb] = true
        state[:open_status_index] = nil
        state[:open_benefit_index] = nil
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

        record_parsed_bound(state, start_on, end_on)
      end

      # A benefit-row window is not a coverage bound. Index 0 is a real row.
      # Subscriber-level dates and the open status row's dates are kept apart.
      def record_parsed_bound(state, start_on, end_on)
        index = state[:open_benefit_index]
        return record_benefit_bound(state, index, start_on, end_on) unless index.nil?
        return unless state[:seen_subscriber]

        if state[:before_first_eb]
          append_bound(state[:subscriber_starts], state[:subscriber_ends], start_on, end_on)
        elsif state[:open_status_index]
          record_status_bound(state, state[:open_status_index], start_on, end_on)
        end
      end

      def record_benefit_bound(state, index, start_on, end_on)
        window = (state[:benefit_windows][index] ||= { starts: [], ends: [] })
        append_bound(window[:starts], window[:ends], start_on, end_on)
      end

      def record_status_bound(state, index, start_on, end_on)
        window = (state[:status_windows][index] ||= { starts: [], ends: [] })
        append_bound(window[:starts], window[:ends], start_on, end_on)
      end

      def append_bound(starts, ends, start_on, end_on)
        starts << start_on if start_on
        ends << end_on if end_on
      end

      def consume_aaa(state, elements)
        state[:aaa_reasons] << aaa_reason_for(elements[3])
      end

      def aaa_reason_for(code)
        AAA_REASONS.fetch(code.to_s, :request_rejected)
      end

      def build_response(state, requested, dos)
        decision = decide(state, requested, dos)
        amount_rows = contributing_rows(state, dos)
        amounts = top_level_amounts(amount_rows, requested, decision[:active])
        identity = deciding_entries(state, requested).map(&:first)
        window = reported_coverage_window(state, decision)

        EligibilityResponse.new(
          active: decision[:active],
          determination: decision[:determination],
          reason: decision[:reason],
          plan_name: plan_name_from(identity),
          group_number: sole(state[:group_numbers]),
          member_identifier: sole(state[:member_ids]),
          coverage_start: window[:start],
          coverage_end: window[:end],
          insurance_types: insurance_types_for(identity),
          copay: amounts[:copay],
          deductible: amounts[:deductible],
          coinsurance: amounts[:coinsurance],
          oop_max: amounts[:oop_max],
          benefits: state[:benefits],
          service_type_details: service_type_details_for(amount_rows),
          other_payers: state[:other_payers].map { |payer| export_other_payer(payer) },
          missing_service_type: decision[:missing_service_type]
        )
      end

      # Benefit rows whose own window excludes the date of service drop out
      # of amounts and service_type_details. The exported benefits stay whole.
      def contributing_rows(state, dos)
        state[:benefits].each_with_index.filter_map do |row, index|
          row unless benefit_window_excludes?(state[:benefit_windows][index], dos)
        end
      end

      def benefit_window_excludes?(window, dos)
        return false if window.nil?

        bound_excludes_dos?(window[:starts], window[:ends], dos)
      end

      def decide(state, requested, dos)
        return undetermined(state[:aaa_reasons].first) if state[:aaa_reasons].any?
        return undetermined(:ambiguous_subscriber) if ambiguous_subscriber?(state)
        return undetermined(:no_subscriber) if no_subscriber?(state)
        return undetermined(:unrecognized_date) if state[:unrecognized_date]

        classify_coverage(state, requested, dos)
      end

      def ambiguous_subscriber?(state)
        state[:subscriber_count] > 1 || state[:dependent_loop] || state[:ins_ambiguous] || state[:late_subscriber]
      end

      # No NM1*IL, or an NM1*IL whose NM109 is blank. A late NM1*IL is
      # :ambiguous_subscriber and is decided before this. An EB with no
      # NM1*IL at all stays here.
      def no_subscriber?(state)
        state[:subscriber_count].zero? || state[:member_ids].empty?
      end

      def classify_coverage(state, requested, dos)
        return undetermined(:conflicting_status) if status_conflict?(state, requested)

        reason = blocking_reason(state, requested)
        return undetermined(reason) if reason
        return undetermined(:no_status) if broad_status_rows(state, requested).empty?

        explicit_decision(state, requested, dos)
      end

      def status_conflict?(state, requested)
        codes = status_codes(broad_status_rows(state, requested))
        conflicting_status?(codes) || capitated_conflict?(state, requested, codes)
      end

      def capitated_conflict?(state, requested, codes)
        return false if codes.empty?

        state[:benefits].any? { |row| capitated_row?(row, requested) }
      end

      def capitated_row?(row, requested)
        CAPITATED_CODES.include?(row[:info_code]) && broadly_applicable?(row[:service_types], requested)
      end

      def blocking_reason(state, requested)
        rows = broadly_applicable_rows(state, requested)
        return :pending_investigation if rows.any? { |row| PENDING_COVERAGE.include?(row[:info_code]) }
        return :service_type_not_confirmed if rows.any? { |row| SERVICE_TYPE_BLOCK_CODES.include?(row[:info_code]) }
        return :spend_down if rows.any? { |row| row[:info_code] == SPEND_DOWN_CODE }
        return :provider_restricted if rows.any? { |row| row[:info_code] == PROVIDER_RESTRICTED_CODE }

        nil
      end

      def broadly_applicable_rows(state, requested)
        state[:benefits].select { |row| broadly_applicable?(row[:service_types], requested) }
      end

      def broad_status_rows(state, requested)
        broadly_applicable_rows(state, requested).select { |row| status_row?(row) }
      end

      def indexed_explicit_status_rows(state, requested)
        state[:benefits].each_with_index.select do |row, _index|
          status_row?(row) && explicitly_applicable?(row[:service_types], requested)
        end
      end

      def deciding_entries(state, requested)
        indexed_explicit_status_rows(state, requested).select { |row, _index| individual?(row) }
      end

      def status_row?(row)
        STATUS_CODES.include?(row[:info_code])
      end

      def status_codes(rows)
        rows.map { |row| row[:info_code] }.uniq
      end

      def explicit_decision(state, requested, dos)
        entries = indexed_explicit_status_rows(state, requested)
        return undetermined(:service_type_not_listed, missing_service_type: requested) if entries.empty?

        deciding = entries.select { |row, _index| individual?(row) }
        return undetermined(:coverage_level_not_individual) if deciding.empty?

        status_decision(state, deciding, dos)
      end

      def status_decision(state, deciding, dos)
        codes = status_codes(deciding.map(&:first))
        return undetermined(:conflicting_status) if conflicting_status?(codes)
        return undetermined(:pending_investigation) if PENDING_COVERAGE.intersect?(codes)
        return inactive_from(state, deciding, dos) if codes.include?(INACTIVE_COVERAGE)

        active_from(state, deciding, dos)
      end

      # Subscriber-level dates plus these rows' own dates.
      def inactive_from(state, deciding, dos)
        starts, ends = owner_bounds(state, deciding)
        inactive_decision(starts, ends, dos)
      end

      # Exclusion uses every counted bound. Begin and end use owner bounds.
      def active_from(state, deciding, dos)
        exclusion_starts, exclusion_ends = counted_bounds(state)
        presence_starts, presence_ends = owner_bounds(state, deciding)
        active_decision(exclusion_starts, exclusion_ends, presence_starts, presence_ends, dos)
      end

      def conflicting_status?(codes)
        active_status = codes.include?(ACTIVE_COVERAGE)
        inactive_status = codes.include?(INACTIVE_COVERAGE)
        pending_status = PENDING_COVERAGE.intersect?(codes)
        (pending_status && (active_status || inactive_status)) || (active_status && inactive_status)
      end

      # No subscriber-level or deciding-inactive dates cannot confirm
      # inactivity. Dates that exclude the date of service are a determined
      # inactive. Dates that still cover it disagree with the inactive row.
      def inactive_decision(starts, ends, dos)
        return undetermined(:no_plan_dates) if starts.empty? && ends.empty?
        return determined(false) if bound_excludes_dos?(starts, ends, dos)

        undetermined(:conflicting_status)
      end

      def active_decision(exclusion_starts, exclusion_ends, presence_starts, presence_ends, dos)
        if bound_excludes_dos?(exclusion_starts, exclusion_ends, dos)
          return undetermined(:date_of_service_outside_plan_dates)
        end
        return undetermined(:no_plan_dates) if presence_starts.empty?
        return undetermined(:open_ended_coverage) if presence_ends.empty?

        determined(true)
      end

      # Every stated begin and end is a bound. The date of service has to
      # satisfy all of them. A window with no begin cannot confirm coverage.
      def bound_excludes_dos?(starts, ends, dos)
        starts.any? { |start_on| dos < start_on } || ends.any? { |end_on| dos > end_on }
      end

      def undetermined(reason, missing_service_type: nil)
        {
          active: nil,
          determination: :could_not_determine,
          reason: reason,
          missing_service_type: missing_service_type
        }
      end

      def determined(active)
        { active: active, determination: :determined, reason: nil, missing_service_type: nil }
      end

      # Latest begin and earliest end of the counted bounds. Ambiguous and
      # missing subscribers report no window, even when dates were read.
      def reported_coverage_window(state, decision)
        return { start: nil, end: nil } if coverage_window_suppressed?(decision)

        starts, ends = counted_bounds(state)
        coverage_window(starts, ends)
      end

      def coverage_window_suppressed?(decision)
        decision[:reason] == :ambiguous_subscriber || decision[:reason] == :no_subscriber
      end

      # Subscriber-level dates plus every broad status row's dates.
      def counted_bounds(state)
        starts = state[:subscriber_starts].dup
        ends = state[:subscriber_ends].dup
        state[:status_windows].each { |window| append_window(starts, ends, window) }
        [ starts, ends ]
      end

      # Subscriber-level dates plus the given rows' own dates.
      def owner_bounds(state, entries)
        starts = state[:subscriber_starts].dup
        ends = state[:subscriber_ends].dup
        entries.each do |_row, index|
          append_window(starts, ends, state[:status_windows][index])
        end
        [ starts, ends ]
      end

      def append_window(starts, ends, window)
        return if window.nil?

        starts.concat(window[:starts])
        ends.concat(window[:ends])
      end

      def coverage_window(starts, ends)
        { start: starts.max, end: ends.min }
      end

      def plan_name_from(rows)
        rows.filter_map { |row| row[:plan_description] }.first
      end

      # Deciding rows with EB01 `1` only. A family-level row, a plan-level
      # row that does not list the requested service, an other-payer row,
      # or a benefit row does not make the answer dual eligible.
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
      # level IND or blank. Rows whose own window excludes the date of
      # service are omitted by the caller. Two distinct numbers are
      # ambiguous and yield nil. An active answer keeps every EB row in
      # `benefits`. EligibilityResponse drops benefit rows and service-type
      # amounts when the answer is not active.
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

      # The library error's message repeats the token. Raise outside that
      # rescue so ParseError#cause stays nil and the token is not carried.
      def decimal(value, element)
        text = value.to_s.strip
        return nil if text.empty?

        amount = begin
          BigDecimal(text)
        rescue ArgumentError
          nil
        end
        raise ParseError, "#{element} is not a number" if amount.nil? || !amount.finite?

        amount
      end

      # Date::Error's cause chain can surface the source line. Raise outside
      # that rescue so ParseError#cause stays nil.
      def parse_x12_date(value)
        parsed = begin
          Date.strptime(value.to_s.strip, "%Y%m%d")
        rescue Date::Error
          nil
        end
        raise ParseError, "DTP03 is not a CCYYMMDD date" if parsed.nil?

        parsed
      end
    end
  end
end
