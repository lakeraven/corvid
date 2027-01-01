# frozen_string_literal: true

require "digest"
require "json"

module Corvid
  # Opens denial work items from this batch via RemittanceClassifier.
  class DenialWorkItems
    CODE_SHAPE = DenialWorkItem::CODE_SHAPE
    RARC_SHAPE = /\A(?:M|MA|N)\d{1,3}\z/
    MAX_CODE_CENTS = 10**12
    LINE_AMOUNTS = %i[paid_amount adjustment_amount denied_amount patient_responsibility].freeze
    LINE_MONEY = %i[adjustment_amount denied_amount patient_responsibility].freeze
    OPEN_OUTCOMES = %i[denied needs_human_review].freeze
    ParsedCode = Struct.new(:token, :cents, :unreadable, keyword_init: true)
    ParsedLine = Struct.new(:codes, :status, :amounts, keyword_init: true)

    def self.open_from_batch(claims, batch) = new(claims, batch).call

    def initialize(claims, batch)
      @claims, @classifier = claims, Rcm::RemittanceClassifier.new
      seen = Set.new
      @batch = Array(batch).select { |remittance| seen.add?(RemittanceAmounts.remittance_key(remittance)) }
    end

    def call
      indexed = @batch.map { |remittance| [ remittance, lines_by_claim(remittance) ] }
      @claims.each { |claim|
        identifier = claim.claim_identifier.to_s.strip
        indexed.each { |remittance, groups| open_for(claim, remittance, groups[identifier]) }
      }
    end

    private

    def lines_by_claim(remittance)
      Array(remittance[:line_items]).each_with_object({}) { |line, groups|
        identifier = line[:claim_identifier].to_s.strip
        (groups[identifier] ||= []) << line if identifier.present?
      }
    end

    def open_for(claim, remittance, raw)
      raw = Array(raw)
      return if raw.empty?

      lines = raw.map { |line| parse_line(line, claim) }
      routing = route(claim, lines)
      return unless OPEN_OUTCOMES.include?(routing.outcome)

      DenialWorkItem.insert_all([ item_row(claim, remittance, lines, routing) ],
                                unique_by: %i[tenant_identifier claim_submission_id remittance_digest])
    end

    def parse_line(line, claim)
      amounts = LINE_AMOUNTS.to_h { |field|
        raw = line[field]
        [ field, stated?(raw) ? cents(raw, claim, field) : nil ]
      }
      codes = Array(line[:adjustment_codes]).map { |raw| parse_code(raw, claim) }
      ParsedLine.new(codes: codes, status: utf8(line[:status]), amounts: amounts)
    end

    def parse_code(raw, claim)
      token, amount = if raw.is_a?(Hash)
        reason = value(raw, :reason_code) || value(raw, :code)
        [ [ value(raw, :group_code), reason ].compact.map { |part| utf8(part).strip }.reject(&:empty?).join("-"),
          value(raw, :amount) ]
      else
        utf8(raw).split(":", 2)
      end
      token = utf8(token).strip.upcase
      return ParsedCode.new(token: token, cents: nil, unreadable: true) unless CODE_SHAPE.match?(token)

      ParsedCode.new(token: token, **read_code_amount(amount, claim))
    end

    def read_code_amount(amount, claim)
      amount = utf8(amount) if amount.is_a?(String)
      return { cents: nil, unreadable: false } unless stated?(amount)

      parsed = cents(amount, claim, :adjustment_codes)
      return { cents: nil, unreadable: true } if parsed.abs > MAX_CODE_CENTS

      { cents: parsed, unreadable: false }
    rescue ArgumentError, RangeError
      { cents: nil, unreadable: true }
    end

    def route(claim, lines)
      determined = !claim.billed_amount_cents.nil? && lines.all? { |line|
        !line.amounts[:paid_amount].nil? && consistent?(line) && line.codes.none?(&:unreadable)
      }
      routing = @classifier.classify(build_claim(claim, lines, determined))
      return routing if determined

      routing.with(outcome: :needs_human_review, work_queue: Rcm::AdjustmentReasonCodes::HUMAN_REVIEW_QUEUE,
                   auto_postable: false, auto_closeable: false)
    end

    def consistent?(line)
      codes = carcs(line)
      return false if line.codes.any? && codes.empty?
      return false if missing_money?(line, codes)
      return partial_kinds_fit?(line, codes) unless codes.all? { |code| !code.cents.nil? }

      stated_adj = !line.amounts[:adjustment_amount].nil? || !line.amounts[:denied_amount].nil?
      adj_ok = !stated_adj || non_pr_cents(line) == adj_denied_cents(line)
      pr = line.amounts[:patient_responsibility]
      adj_ok && (pr.nil? || pr_cents(line) == pr)
    end

    def missing_money?(line, codes)
      codes.any? && codes.any? { |code| code.cents.nil? } && !line_money?(line)
    end

    def partial_kinds_fit?(line, codes)
      kind_fit?(codes, false, adj_denied_cents(line)) &&
        kind_fit?(codes, true, line.amounts[:patient_responsibility] || 0)
    end

    def kind_fit?(codes, patient, figure)
      group = codes.select { |code| pr?(code) == patient }
      stated = group.filter_map(&:cents)
      group.size == stated.size ? stated.sum == figure : stated.sum <= figure
    end

    def line_money?(line) = LINE_MONEY.any? { |field| !line.amounts[field].nil? }

    def build_claim(claim, lines, determined)
      denied = lines.any? { |line| line.status == "denied" }
      Rcm::RemittanceClaim.new(
        claim_identifier: claim.claim_identifier.to_s,
        status_code: denied ? Rcm::CLAIM_STATUS_DENIED : Rcm::CLAIM_STATUS_PROCESSED_PRIMARY,
        billed_amount: major(claim.billed_amount_cents || 0, claim),
        paid_amount: major(determined ? paid_cents(lines) : 0, claim),
        adjustments: lines.flat_map { |line| adjustments_for(claim, line) },
        remark_codes: lines.flat_map { |line| line.codes.select { |code| rarc?(code) }.map(&:token) }
      )
    end

    def adjustments_for(claim, line)
      codes = carcs(line)
      return [] if codes.empty?
      return codes.map { |code| adjustment(code, code.cents, claim) } if codes.all? { |c| !c.cents.nil? }

      cents = attributed_cents(line, codes)
      codes.each_with_index.map { |code, i| adjustment(code, cents[i], claim) }
    end

    def attributed_cents(line, codes)
      cents = Array.new(codes.size, 0)
      if (i = codes.index { |code| !pr?(code) })
        cents[i] += adj_denied_cents(line)
      end
      if (i = codes.index { |code| pr?(code) })
        cents[i] += line.amounts[:patient_responsibility] || 0
      end
      cents
    end

    def adjustment(code, amount_cents, claim)
      token = code.token
      group, reason = if CODE_SHAPE.match?(token)
        parts = token.split("-", 2)
        parts.size == 2 ? parts : [ "", parts.first ]
      else
        [ "ZZ", "9999" ]
      end
      Rcm::Adjustment.new(group_code: group, reason_code: reason, amount: major(amount_cents, claim))
    end

    def item_row(claim, remittance, lines, routing)
      now = Time.current
      tokens = lines.flat_map { |line| line.codes.filter_map { |code| code.token if CODE_SHAPE.match?(code.token) } }
      {
        tenant_identifier: claim.tenant_identifier, facility_identifier: claim.facility_identifier,
        claim_submission_id: claim.id, work_queue: routing.work_queue.to_s, outcome: routing.outcome.to_s,
        status: "open", currency_iso: claim.currency_iso, remittance_digest: digest_for(remittance, lines),
        adjustment_codes: tokens.uniq, assigned_to_identifier: nil, created_at: now, updated_at: now,
        billed_amount_cents: claim.billed_amount_cents,
        paid_amount_cents: lines.all? { |line| !line.amounts[:paid_amount].nil? } ? paid_cents(lines) : nil,
        adjustment_amount_cents: stored_from(lines, :adjustment),
        patient_responsibility_cents: stored_from(lines, :pr)
      }
    end

    def stored_from(lines, kind)
      if kind == :pr && lines.any? { |line| !line.amounts[:patient_responsibility].nil? }
        return lines.sum { |line| line.amounts[:patient_responsibility] || 0 }
      end
      if kind != :pr && lines.any? { |line| !line.amounts[:adjustment_amount].nil? || !line.amounts[:denied_amount].nil? }
        return lines.sum { |line| adj_denied_cents(line) }
      end

      codes = lines.flat_map { |line| carcs(line) }.select { |code| kind == :pr ? pr?(code) : !pr?(code) }
      codes.any? && codes.all? { |code| !code.cents.nil? } ? codes.sum(&:cents) : nil
    end

    def paid_cents(lines) = lines.sum { |line| line.amounts[:paid_amount] }
    def adj_denied_cents(line) = (line.amounts[:adjustment_amount] || 0) + (line.amounts[:denied_amount] || 0)
    def non_pr_cents(line) = carcs(line).reject { |code| pr?(code) }.sum { |code| code.cents || 0 }
    def pr_cents(line) = carcs(line).select { |code| pr?(code) }.sum { |code| code.cents || 0 }
    def pr?(code) = code.token == "PR" || code.token.start_with?("PR-")
    def rarc?(code) = code.cents.nil? && !code.unreadable && RARC_SHAPE.match?(code.token)
    def carcs(line) = line.codes.reject { |code| rarc?(code) }

    def digest_for(remittance, lines)
      identifier = remittance_id(remittance)
      return Digest::SHA256.hexdigest(identifier) if identifier

      payload = JSON.generate(
        "payment_date" => canonical_date(remittance[:payment_date]),
        "payer_name" => utf8(remittance[:payer_name]),
        "total_paid" => utf8(remittance[:total_paid]),
        "lines" => lines.map { |line| canonical_line(line) }.sort
      )
      Digest::SHA256.hexdigest(payload)
    end

    def remittance_id(remittance)
      raw = remittance[:remittance_identifier]
      raw = utf8(raw) if raw.is_a?(String)
      raw.presence&.to_s
    end

    def canonical_line(line)
      codes = line.codes.map { |code|
        [ CODE_SHAPE.match?(code.token) ? code.token : "?", code.cents, code.unreadable ]
      }.sort_by { |token, cents, unreadable| "#{token}:#{cents}:#{unreadable}" }
      { "codes" => codes, "status" => line.status,
        "amounts" => LINE_AMOUNTS.to_h { |field| [ field.to_s, line.amounts[field] ] } }.to_json
    end

    def canonical_date(value)
      return utf8(value) if value.nil?
      return value.to_date.iso8601 if value.is_a?(Date) || value.is_a?(Time)

      Date.iso8601(utf8(value)).iso8601
    rescue Date::Error, ArgumentError, EncodingError
      utf8(value)
    end

    def cents(amount, claim, field)
      RemittanceAmounts.cents(amount, claim.currency_iso, claim_identifier: claim.claim_identifier, field: field)
    end

    def major(amount_cents, claim) = Money.new(amount_cents, claim.currency_iso).amount
    def stated?(value) = !value.nil? && !(value.is_a?(String) && value.strip.empty?)
    def utf8(value) = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub

    def value(hash, key)
      return unless hash.respond_to?(:[])

      hash[key].nil? ? hash[key.to_s] : hash[key]
    end
  end
end
