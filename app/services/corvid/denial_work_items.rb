# frozen_string_literal: true

require "digest"
require "json"

module Corvid
  # Opens denial work items from this batch via RemittanceClassifier.
  class DenialWorkItems
    CODE_SHAPE = DenialWorkItem::CODE_SHAPE
    LINE_AMOUNTS = %i[paid_amount adjustment_amount denied_amount patient_responsibility].freeze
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
      @claims.each { |claim| @batch.each { |remittance| open_for(claim, remittance) } }
    end

    private

    def open_for(claim, remittance)
      raw = Array(value(remittance, :line_items)).select { |line|
        identifier = value(line, :claim_identifier).to_s.strip
        identifier.present? && identifier == claim.claim_identifier.to_s.strip
      }
      return if raw.empty?

      lines = raw.map { |line| parse_line(line, claim) }
      routing = route(claim, lines)
      return unless OPEN_OUTCOMES.include?(routing.outcome)

      DenialWorkItem.insert_all([ item_row(claim, remittance, lines, routing) ],
                                unique_by: %i[tenant_identifier claim_submission_id remittance_digest])
    end

    def parse_line(line, claim)
      amounts = LINE_AMOUNTS.to_h { |field|
        raw = value(line, field)
        [ field, stated?(raw) ? cents(raw, claim, field) : nil ]
      }
      codes = Array(value(line, :adjustment_codes)).map { |raw| parse_code(raw, claim) }
      ParsedLine.new(codes: codes, status: value(line, :status).to_s, amounts: amounts)
    end

    def parse_code(raw, claim)
      token, amount = if raw.is_a?(Hash)
        reason = value(raw, :reason_code) || value(raw, :code)
        [ [ value(raw, :group_code), reason ].compact.map { |part| part.to_s.strip }.reject(&:empty?).join("-"),
          value(raw, :amount) ]
      else
        raw.to_s.split(":", 2)
      end
      ParsedCode.new(token: token.to_s.strip.upcase, **read_code_amount(amount, claim))
    end

    def read_code_amount(amount, claim)
      return { cents: nil, unreadable: false } unless stated?(amount)

      { cents: cents(amount, claim, :adjustment_codes), unreadable: false }
    rescue ArgumentError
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
      return true unless line.codes.all? { |code| !code.cents.nil? }

      stated_adj = !line.amounts[:adjustment_amount].nil? || !line.amounts[:denied_amount].nil?
      adj_ok = !stated_adj || non_pr_cents(line) == adj_denied_cents(line)
      pr = line.amounts[:patient_responsibility]
      adj_ok && (pr.nil? || pr_cents(line) == pr)
    end

    def build_claim(claim, lines, determined)
      denied = lines.any? { |line| line.status == "denied" }
      Rcm::RemittanceClaim.new(
        claim_identifier: claim.claim_identifier.to_s,
        status_code: denied ? Rcm::CLAIM_STATUS_DENIED : Rcm::CLAIM_STATUS_PROCESSED_PRIMARY,
        billed_amount: major(claim.billed_amount_cents || 0, claim),
        paid_amount: major(determined ? paid_cents(lines) : 0, claim),
        adjustments: lines.flat_map { |line| adjustments_for(claim, line) }
      )
    end

    def adjustments_for(claim, line)
      return [] if line.codes.empty?
      return line.codes.map { |code| adjustment(code, code.cents, claim) } if line.codes.all? { |c| !c.cents.nil? }

      explained = %i[adjustment_amount denied_amount patient_responsibility].sum { |f| line.amounts[f] || 0 }
      line.codes.each_with_index.map { |code, i| adjustment(code, i.zero? ? explained : 0, claim) }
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

      codes = lines.flat_map(&:codes).select { |code| kind == :pr ? pr?(code) : !pr?(code) }
      codes.any? && codes.all? { |code| !code.cents.nil? } ? codes.sum(&:cents) : nil
    end

    def paid_cents(lines) = lines.sum { |line| line.amounts[:paid_amount] }
    def adj_denied_cents(line) = (line.amounts[:adjustment_amount] || 0) + (line.amounts[:denied_amount] || 0)
    def non_pr_cents(line) = line.codes.reject { |code| pr?(code) }.sum { |code| code.cents || 0 }
    def pr_cents(line) = line.codes.select { |code| pr?(code) }.sum { |code| code.cents || 0 }
    def pr?(code) = code.token == "PR" || code.token.start_with?("PR-")

    def digest_for(remittance, lines)
      identifier = value(remittance, :remittance_identifier).presence
      return Digest::SHA256.hexdigest(identifier.to_s) if identifier

      canon = lines.map { |line|
        codes = line.codes.select { |code| CODE_SHAPE.match?(code.token) }.map { |code| [ code.token, code.cents ] }
        { "codes" => codes.sort, "status" => line.status,
          "amounts" => LINE_AMOUNTS.to_h { |field| [ field.to_s, line.amounts[field] ] } }.to_json
      }
      payload = JSON.generate("payment_date" => canonical_date(value(remittance, :payment_date)), "lines" => canon.sort)
      Digest::SHA256.hexdigest(payload)
    end

    def canonical_date(value)
      return value.to_date.iso8601 if value.is_a?(Date) || value.is_a?(Time)

      Date.iso8601(value.to_s).iso8601
    rescue Date::Error
      value.to_s
    end

    def cents(amount, claim, field)
      RemittanceAmounts.cents(amount, claim.currency_iso, claim_identifier: claim.claim_identifier, field: field)
    end

    def major(amount_cents, claim) = Money.new(amount_cents, claim.currency_iso).amount
    def stated?(value) = !value.nil? && !(value.is_a?(String) && value.strip.empty?)

    def value(hash, key)
      return unless hash.respond_to?(:[])

      hash[key].nil? ? hash[key.to_s] : hash[key]
    end
  end
end
