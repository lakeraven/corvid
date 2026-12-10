# frozen_string_literal: true

require "bigdecimal"
require "date"

require_relative "eligibility_response"

module Corvid
  module Rcm
    # Minimal reader for the X12 271 Eligibility Benefit Response (005010X279A1).
    #
    # A fixture reader: enough of the real syntax to decide coverage from a
    # 271. ISA/GS validation beyond the segment separators, 270 generation,
    # and live transport are out of scope. One ST/SE transaction per file.
    # The ST/SE segment count is checked. A segment that belongs inside the
    # transaction but sits outside ST/SE is refused, because SE01 does not
    # cover it.
    #
    # Eligibility fails closed. `active` is true only for an explicit EB01
    # `1` when the date of service is on or after the plan begin and, when an
    # end is present, on or before that end (DTP 346, 347, and 291). A begin
    # with no end covers every date of service on or after the begin. `active`
    # is false only for an explicit EB01 `6`. Anything else is undetermined
    # (`active` nil) with a reason: no applicable status, any AAA, a pending
    # EB01 (5, 7, or 8), conflicting status rows, plan dates that cannot be
    # confirmed, a date of service outside the dates the 271 states, or more
    # than one subscriber. Top-level benefit amounts are present only on an
    # active response.
    #
    # EB01 `2`, `3`, and `4` (capitated active) are not read as active in this
    # slice and yield `:no_status` (fail closed).
    #
    # One subscriber per answer. More than one `NM1*IL`, or any dependent
    # loop (an `NM1*03`, or an `HL` whose HL03 is `23`), is undetermined with
    # reason `:ambiguous_subscriber`. An AAA still takes precedence.
    #
    # NM1*IL contributes element 09, the member identifier. The person's name
    # elements are never stored. Dependent names are never stored either. An
    # organization NM1*PR that follows EB*R (entity type 2) may contribute
    # its organization name; a person's name on an NM1 is not kept.
    #
    # EB positions: EB01 info code, EB02 coverage level, EB03 service types
    # split on `^`, EB04 insurance type, EB05 plan description, EB06 time
    # period, EB07 amount, EB08 percent as a decimal fraction, EB12
    # in-network indicator.
    class Edi271Reader
      class ParseError < StandardError; end

      SEGMENT_TERMINATOR = "~"
      ELEMENT_SEPARATOR = "*"
      REPETITION_SEPARATOR = "^"

      # Segments that mean something only inside the ST/SE transaction. One
      # that appears outside it is not covered by SE01, so it is refused.
      TRANSACTION_SEGMENTS = %w[AAA DTP EB HL NM1 REF].freeze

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
      DEPENDENT_CODE = "03"
      DEPENDENT_LEVEL = "23"
      PAYER_CODE = "PR"
      NON_PERSON = "2"
      GROUP_QUALIFIER = "6P"
      INDIVIDUAL = "IND"

      PLAN_BEGIN = "346"
      PLAN_END = "347"
      PLAN_RANGE = "291"
      DATE_FORMAT = "D8"
      RANGE_FORMAT = "RD8"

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

      def initialize(source)
        @source = source.to_s
      end

      def parse(service_type_code:, date_of_service:)
        requested = normalize_service_type(service_type_code)
        dos = normalize_date_of_service(date_of_service)
        state = collect(split_segments(@source), requested)
        build_response(state, requested, dos)
      end

      private

      def normalize_service_type(value)
        code = value.to_s.strip
        raise ParseError, "service type code is blank" if code.empty?

        code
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
          if outside_transaction?(position, envelope, first_st) && TRANSACTION_SEGMENTS.include?(elements[0])
            raise ParseError, "#{elements[0]} segment outside the ST/SE transaction"
          end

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
          other_payer_open: false
        }
      end

      def outside_transaction?(position, envelope, first_st)
        return true if envelope[:se_position]
        return true if first_st && position < first_st

        false
      end

      def consume(state, envelope, elements, position, requested)
        case elements[0]
        when "ST"
          consume_st(envelope, elements, position)
        when "SE"
          envelope[:se_position] = position
          envelope[:se_count] = elements[1]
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
        raise ParseError, "ST01 is #{elements[1].inspect}, expected 271" unless elements[1] == TRANSACTION_SET

        envelope[:st_position] = position
      end

      # SE01 counts the segments from ST through SE inclusive.
      def assert_envelope!(envelope)
        raise ParseError, "missing ST transaction header" unless envelope[:st_position]
        raise ParseError, "missing SE transaction trailer; the file is truncated" unless envelope[:se_position]

        actual = envelope[:se_position] - envelope[:st_position] + 1
        return if envelope[:se_count].to_s.strip == actual.to_s

        raise ParseError,
              "SE01 declares #{envelope[:se_count].inspect} segments but the transaction has #{actual}"
      end

      def consume_eb(state, elements, requested)
        row = parse_eb(elements)
        state[:benefits] << row
        if row[:info_code] == OTHER_PAYER_CODE && applicable?(row[:service_types], requested)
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
          amount: decimal(elements[7]),
          percent: decimal(elements[8]),
          in_network: text_or_nil(elements[12])
        }
      end

      def service_type_list(value)
        value.to_s.split(REPETITION_SEPARATOR).map(&:strip).reject(&:empty?)
      end

      # Status and other-payer rows apply when EB03 is blank, lists the
      # requested service type, or lists health-benefit plan coverage (30).
      def applicable?(service_types, requested)
        service_types.empty? || service_types.include?(requested) || service_types.include?(HEALTH_PLAN_COVERAGE)
      end

      def consume_nm1(state, elements)
        case elements[1]
        when SUBSCRIBER_CODE
          state[:subscriber_count] += 1
          # Element 09 only. Elements 03-07 are a person's name and are dropped.
          member_id = text_or_nil(elements[9])
          state[:member_ids] << member_id if member_id
        when DEPENDENT_CODE
          # A dependent loop. Name elements are never stored.
          state[:dependent_loop] = true
        when PAYER_CODE
          attach_other_payer(state, elements) if state[:other_payer_open]
        end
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
        qualifier = elements[1]
        return unless [ PLAN_BEGIN, PLAN_END, PLAN_RANGE ].include?(qualifier)

        start_on, end_on = plan_dates(qualifier, elements[2], elements[3])
        state[:starts] << start_on if start_on
        state[:ends] << end_on if end_on
      end

      def plan_dates(qualifier, format, raw)
        text = text_or_nil(raw)
        raise ParseError, "missing DTP03 date for qualifier #{qualifier}" if text.nil?

        case format
        when DATE_FORMAT
          single_plan_date(qualifier, parse_x12_date(text))
        when RANGE_FORMAT
          range_plan_dates(qualifier, text)
        else
          raise ParseError, "unsupported DTP02 date format #{format.inspect}"
        end
      end

      def single_plan_date(qualifier, date)
        case qualifier
        when PLAN_BEGIN then [ date, nil ]
        when PLAN_END then [ nil, date ]
        else [ date, date ]
        end
      end

      def range_plan_dates(qualifier, text)
        start_raw, end_raw = text.split("-", 2)
        if text_or_nil(start_raw).nil? || text_or_nil(end_raw).nil?
          raise ParseError, "DTP03 range is not an RD8 date range"
        end

        start_on = parse_x12_date(start_raw)
        end_on = parse_x12_date(end_raw)
        raise ParseError, "DTP03 range ends before it starts" if end_on < start_on

        case qualifier
        when PLAN_BEGIN then [ start_on, nil ]
        when PLAN_END then [ nil, end_on ]
        else [ start_on, end_on ]
        end
      end

      def consume_aaa(state, elements)
        state[:aaa_reasons] << aaa_reason_for(elements[3])
      end

      def aaa_reason_for(code)
        AAA_REASONS.fetch(code.to_s, :request_rejected)
      end

      def build_response(state, requested, dos)
        period = coverage_period(state[:starts], state[:ends])
        active, determination, reason = decide(state, requested, period, dos)
        amounts = top_level_amounts(state[:benefits], requested, active)
        rows = applicable_rows(state, requested)

        EligibilityResponse.new(
          active: active,
          determination: determination,
          reason: reason,
          plan_name: plan_name_from(status_rows(rows)),
          group_number: sole(state[:group_numbers]),
          member_identifier: sole(state[:member_ids]),
          coverage_start: period[:start],
          coverage_end: period[:end],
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

      def decide(state, requested, period, dos)
        if state[:aaa_reasons].any?
          return [ nil, :could_not_determine, state[:aaa_reasons].first ]
        end
        return undetermined(:ambiguous_subscriber) if ambiguous_subscriber?(state)

        determination_for(status_codes(status_rows(applicable_rows(state, requested))), period, dos)
      end

      def ambiguous_subscriber?(state)
        state[:subscriber_count] > 1 || state[:dependent_loop]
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

      def determination_for(codes, period, dos)
        return undetermined(:no_status) if codes.empty?

        active_status = codes.include?(ACTIVE_COVERAGE)
        inactive_status = codes.include?(INACTIVE_COVERAGE)
        pending_status = PENDING_COVERAGE.intersect?(codes)

        if (pending_status && (active_status || inactive_status)) || (active_status && inactive_status)
          return undetermined(:conflicting_status)
        end
        return undetermined(:pending_investigation) if pending_status
        return [ false, :determined, nil ] if inactive_status

        active_decision(period, dos)
      end

      def active_decision(period, dos)
        if period[:status] == :missing || period[:status] == :unconfirmed
          return undetermined(:no_plan_dates)
        end
        return undetermined(:date_of_service_outside_plan_dates) if outside_period?(period, dos)

        [ true, :determined, nil ]
      end

      def undetermined(reason)
        [ nil, :could_not_determine, reason ]
      end

      def outside_period?(period, dos)
        dos < period[:start] || (period[:end] && dos > period[:end])
      end

      def coverage_period(starts, ends)
        distinct_starts = starts.uniq
        distinct_ends = ends.uniq
        if distinct_starts.length > 1 || distinct_ends.length > 1
          return { status: :unconfirmed, start: nil, end: nil }
        end

        start_on = distinct_starts.first
        end_on = distinct_ends.first
        return { status: :missing, start: nil, end: end_on } if start_on.nil?
        return { status: :unconfirmed, start: nil, end: nil } if end_on && start_on > end_on

        { status: end_on ? :bounded : :open, start: start_on, end: end_on }
      end

      def plan_name_from(rows)
        rows.filter_map { |row| row[:plan_description] }.first
      end

      def insurance_types_for(rows)
        rows.filter_map { |row| row[:insurance_type] }.uniq
      end

      def sole(values)
        unique = values.uniq
        unique.one? ? unique.first : nil
      end

      # Top-level amounts use the requested service type only, at coverage
      # level IND or blank. Two distinct numbers are ambiguous and yield nil.
      # Every EB row remains in `benefits` either way.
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

      def split_segments(source)
        source.split(SEGMENT_TERMINATOR).filter_map do |raw|
          segment = raw.strip
          next if segment.empty?

          segment.split(ELEMENT_SEPARATOR, -1).map { |element| element.strip }
        end
      end

      def text_or_nil(value)
        text = value.to_s.strip
        text.empty? ? nil : text
      end

      def decimal(value)
        text = value.to_s.strip
        return nil if text.empty?

        amount = BigDecimal(text)
        raise ParseError, "not a finite amount: #{value.inspect}" unless amount.finite?

        amount
      rescue ArgumentError
        raise ParseError, "not a numeric value: #{value.inspect}"
      end

      def parse_x12_date(value)
        Date.strptime(value.to_s.strip, "%Y%m%d")
      rescue Date::Error
        raise ParseError, "not a CCYYMMDD date: #{value.inspect}"
      end
    end
  end
end
