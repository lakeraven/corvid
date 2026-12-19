# frozen_string_literal: true

require "csv"

module Corvid
  # Read-only program reimbursement report over paid claim submissions (#183).
  #
  # Reads Corvid::ClaimSubmission rows of the given tenant with status "paid"
  # and a service_date inside [service_from, service_to] (inclusive), or with
  # no service_date, in one query, so dated and undated claims come from one
  # consistent read. service_from and service_to must be Date instances
  # (not DateTime or Time). Billed
  # and paid totals restate the stored amounts; nothing is recomputed. The
  # stored state_share_cents / county_share_cents columns are not read.
  #
  # Claim submissions carry no program attribution, so the report covers
  # every paid claim of the tenant in the range and applies the named
  # program's share rule to all of them; program_identifier selects the rule,
  # not the claims.
  #
  # Shares come from the one Corvid::ProgramShareRule of the tenant and
  # program whose window covers the whole range. Per claim, the state share
  # is paid * state_bp / 10000 rounded half up, and the local share is the
  # rest, so state + local == paid at every level. With no rule, more than
  # one overlapping rule, or a rule that does not cover the range, every
  # share is nil with the reason. A nil paid amount makes that group's paid
  # total and shares nil (:missing_paid_amount); a nil billed amount makes
  # its billed total nil. Nil is never treated as 0.
  #
  # A paid claim of the tenant with no service_date cannot be placed in or
  # out of the range, so it fails closed: it is counted in
  # undated_paid_claim_count, and the summary totals of its currency and the
  # by_provider totals of its provider and currency have nil billed, paid and
  # shares (:missing_service_date), even with no dated claim in that group.
  # It could belong to any quarter, so every by_quarter entry of its currency
  # also has nil billed, paid and shares (:missing_service_date); no
  # by_quarter entry is created for it, since it has no quarter. Groups of
  # other currencies are unaffected. claim_count counts dated in-range claims
  # only.
  # Reason precedence: rule reason, :missing_service_date,
  # :missing_paid_amount.
  #
  # report.shares_status and report.shares_reason describe the share rule
  # only. A group can still have shares_reason :missing_service_date or
  # :missing_paid_amount while report.shares_status is :determined.
  #
  # In the CSV, a currency that is unknown or whose minor unit is not a power
  # of ten has every money cell "could not determine".
  #
  # The tenant filter is explicit and ignores the ambient TenantContext.
  # Amounts are integer minor units, grouped by currency and never summed
  # across currencies (ADR 0004).
  class ProgramReimbursementReportService
    COULD_NOT_DETERMINE = "could not determine"
    CSV_HEADERS = %w[group currency claim_count billed paid state_share local_share].freeze
    SUMMARY_GROUP = "all"
    FORMULA_PREFIXES = [ "=", "+", "-", "@", "\t", "\r" ].freeze

    Totals = Data.define(:claim_count, :billed_cents, :paid_cents,
                         :state_share_cents, :local_share_cents, :shares_reason) do
      def shares_determined?
        shares_reason.nil?
      end
    end

    Report = Data.define(:summary, :by_provider, :by_quarter, :share_rule, :shares_status, :shares_reason,
                         :undated_paid_claim_count) do
      def to_csv(group_by: :summary)
        groups = { summary: summary_rows, provider: by_provider, quarter: by_quarter }.fetch(group_by) do
          raise ArgumentError, "group_by must be :summary, :provider or :quarter, got #{group_by.inspect}"
        end

        CSV.generate do |csv|
          csv << CSV_HEADERS
          groups.sort_by { |(group, currency), _| [ group.to_s, currency.to_s ] }.each do |(group, currency), totals|
            csv << [ csv_text(group), csv_text(currency), totals.claim_count,
                     *totals.to_h.values_at(:billed_cents, :paid_cents, :state_share_cents, :local_share_cents)
                                 .map { |cents| format_amount(cents, currency) } ]
          end
        end
      end

      private

      def summary_rows
        summary.transform_keys { |currency| [ SUMMARY_GROUP, currency ] }
      end

      def csv_text(value)
        text = value.to_s
        text.start_with?(*FORMULA_PREFIXES) ? "'#{text}" : text
      end

      # Fixed point from integer minor units using the currency's exponent.
      # An unknown currency, or one whose minor unit is not a power of ten,
      # cannot be written as a decimal and is "could not determine".
      def format_amount(cents, currency_iso)
        return COULD_NOT_DETERMINE if cents.nil?

        exponent = decimal_exponent(currency_iso)
        return COULD_NOT_DETERMINE if exponent.nil?
        return cents.to_s if exponent.zero?

        units, minor = cents.abs.divmod(10**exponent)
        "#{"-" if cents.negative?}#{units}.#{minor.to_s.rjust(exponent, "0")}"
      end

      # The exponent when subunit_to_unit is exactly 10**exponent, else nil.
      def decimal_exponent(currency_iso)
        currency = Money::Currency.new(currency_iso)
        exponent = currency.exponent
        return nil unless exponent.is_a?(Integer) && exponent >= 0
        return nil unless currency.subunit_to_unit == 10**exponent

        exponent
      rescue Money::Currency::UnknownCurrency
        nil
      end
    end

    def self.call(**kwargs)
      new(**kwargs).call
    end

    def initialize(tenant_identifier:, program_identifier:, service_from:, service_to:)
      unless tenant_identifier.is_a?(String) && tenant_identifier.present?
        raise ArgumentError, "tenant_identifier must be a non-blank String"
      end
      unless program_identifier.is_a?(String) && program_identifier.present?
        raise ArgumentError, "program_identifier must be a non-blank String"
      end
      # instance_of?, not is_a?: DateTime is a Date subclass and is refused.
      raise ArgumentError, "service_from must be a Date" unless service_from.instance_of?(::Date)
      raise ArgumentError, "service_to must be a Date" unless service_to.instance_of?(::Date)
      raise ArgumentError, "service_from must not be after service_to" if service_from > service_to

      @tenant_identifier = tenant_identifier
      @program_identifier = program_identifier
      @service_from = service_from
      @service_to = service_to
    end

    def call
      rule, rule_reason = select_share_rule
      summary = {}
      by_provider = {}
      by_quarter = {}

      undated, dated = claim_rows.partition { |_provider, service_date, *| service_date.nil? }

      dated.each do |provider, service_date, currency, billed, paid|
        shares = split(paid, rule) unless rule_reason
        [ [ summary, currency ], [ by_provider, [ provider, currency ] ],
          [ by_quarter, [ quarter_key(service_date), currency ] ] ].each do |groups, key|
          add(groups[key] ||= new_accumulator, billed, paid, shares)
        end
      end

      undated.each do |provider, _service_date, currency|
        [ [ summary, currency ], [ by_provider, [ provider, currency ] ] ].each do |groups, key|
          (groups[key] ||= new_accumulator)[:missing_service_date] = true
        end
      end

      # An undated claim has no quarter: mark the existing quarters of its
      # currency, and create none.
      undated_currencies = undated.map { |_provider, _service_date, currency| currency }.uniq
      by_quarter.each do |(_quarter, currency), acc|
        acc[:missing_service_date] = true if undated_currencies.include?(currency)
      end

      Report.new(
        summary: finish(summary, rule_reason),
        by_provider: finish(by_provider, rule_reason),
        by_quarter: finish(by_quarter, rule_reason),
        share_rule: rule,
        shares_status: rule_reason ? :could_not_determine : :determined,
        shares_reason: rule_reason,
        undated_paid_claim_count: undated.size
      )
    end

    private

    # Paid claims of the tenant dated in range or undated, in one query:
    # [provider, service_date, currency, billed, paid] each.
    def claim_rows
      paid = ClaimSubmission.unscoped.where(tenant_identifier: @tenant_identifier, status: "paid")
      paid.where(service_date: @service_from..@service_to)
          .or(paid.where(service_date: nil))
          .order(:id)
          .pluck(:provider_identifier, :service_date, :currency_iso,
                 :billed_amount_cents, :paid_amount_cents)
    end

    # [rule, nil] when exactly one rule covers the range, else [nil, reason].
    def select_share_rule
      rules = ProgramShareRule.unscoped
                              .where(tenant_identifier: @tenant_identifier, program_identifier: @program_identifier)
                              .where(effective_on: ..@service_to, effective_until: @service_from..)
                              .to_a
      return [ nil, :no_share_rule ] if rules.empty?
      return [ nil, :ambiguous_share_rule ] if rules.size > 1

      rule = rules.first
      return [ nil, :share_rule_does_not_cover_range ] unless rule.covers?(@service_from, @service_to)

      [ rule, nil ]
    end

    # [state, local] for one claim; nil when the paid amount is missing.
    def split(paid, rule)
      return nil if paid.nil?

      state = Rational(paid * rule.state_share_basis_points, ProgramShareRule::TOTAL_BASIS_POINTS).round(half: :up)
      [ state, paid - state ]
    end

    def quarter_key(date)
      "#{date.year}-Q#{((date.month - 1) / 3) + 1}"
    end

    def new_accumulator
      { count: 0, billed: 0, paid: 0, state: 0, local: 0, missing_paid: false, missing_service_date: false }
    end

    def add(acc, billed, paid, shares)
      acc[:count] += 1
      acc[:billed] = billed.nil? || acc[:billed].nil? ? nil : acc[:billed] + billed
      acc[:missing_paid] ||= paid.nil?
      acc[:paid] = paid.nil? || acc[:paid].nil? ? nil : acc[:paid] + paid
      return unless shares

      acc[:state] += shares[0]
      acc[:local] += shares[1]
    end

    def finish(groups, rule_reason)
      groups.transform_values do |acc|
        undated = acc[:missing_service_date]
        reason = rule_reason || (:missing_service_date if undated) || (:missing_paid_amount if acc[:missing_paid])
        Totals.new(
          claim_count: acc[:count],
          billed_cents: undated ? nil : acc[:billed],
          paid_cents: undated ? nil : acc[:paid],
          state_share_cents: reason ? nil : acc[:state],
          local_share_cents: reason ? nil : acc[:local],
          shares_reason: reason
        )
      end.freeze
    end
  end
end
