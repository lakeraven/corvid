# frozen_string_literal: true

module Corvid
  # Offers deferred referrals whose cost fits the remaining budget for
  # re-review, highest medical priority first, and records staff outcomes.
  # Never writes a referral or determination; reads only the stored
  # medical_priority (nil or below 1 is not recorded and sorts last). A
  # budget summary that is missing, unparseable, non-finite, has no positive
  # total, or has remaining above total is :balance_unknown. Each cost is
  # compared on its own. Offers are kept per fund (the service facility, or
  # nil for the tenant-wide budget).
  class DeferredReviewQueue
    include ExplicitTenantScope

    class NotDeferredError < StandardError; end
    class StaleOfferError < StandardError; end

    PRIORITY_NOT_RECORDED = "priority_not_recorded"
    COMPARABLE_CURRENCY = "USD"

    Result = Struct.new(:status, :balance, :entries, :not_assessed, keyword_init: true)
    Entry = Struct.new(:referral, :medical_priority, :deferred_at, :reason, :offer, :previous_outcome, keyword_init: true)
    NotAssessed = Struct.new(:referral, :reason, keyword_init: true)

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil, adapter: Corvid.adapter)
      assign_explicit_scope!(tenant: tenant, facility: facility)
      @adapter = adapter
    end

    def produce
      guard_ambient_tenant!
      with_service_tenant do
        PrcReferral.transaction { produce_within_transaction }
      end
    end

    # Only the passed offer's id is used; offer and referral are re-read.
    # Raises StaleOfferError when a newer offer exists in the same fund or
    # the referral no longer matches what the offer showed.
    def record_outcome!(offer, outcome:, decided_by_identifier:)
      guard_ambient_tenant!
      with_service_tenant do
        PrcReferral.transaction do
          stored = DeferredReviewOffer.find_by(id: offer&.id)
          raise CrossTenantAccessError, "deferred review offer not found for this tenant" if stored.nil?

          referral = PrcReferral.lock("FOR UPDATE").find_by(id: stored.prc_referral_id)
          guard_referral_scope!(referral)
          raise NotDeferredError, "referral is no longer deferred" unless referral.status == "deferred"
          guard_current_offer!(stored, referral) if stored.outcome.nil?

          DeferredReviewOutcome.create!(
            tenant_identifier: tenant,
            facility_identifier: stored.facility_identifier,
            deferred_review_offer: stored,
            outcome: outcome,
            decided_by_identifier: decided_by_identifier,
            decided_at: Time.current
          )
        end
      end
    end

    private

    def read_balance
      summary = @adapter.get_budget_summary(facility_identifier: facility)
      return nil unless summary.is_a?(Hash)

      total = exact_decimal(summary[:total_budget] || summary[:total])
      remaining = exact_decimal(summary[:remaining])
      return nil if total.nil? || remaining.nil? || total <= 0 || remaining > total

      remaining
    rescue Corvid::Adapters::UnsupportedOperation
      nil
    end

    # A Float is rounded to 6 places first, dropping binary noise well below a cent.
    def exact_decimal(value)
      return nil unless value.is_a?(Numeric) || value.is_a?(String)
      return nil if value.is_a?(Float) && !value.finite?

      value = value.round(6) if value.is_a?(Float)
      decimal = BigDecimal(value.to_s)
      decimal.finite? ? decimal : nil
    rescue ArgumentError, TypeError
      nil
    end

    def produce_within_transaction
      referrals = locked_deferred_referrals
      balance = read_balance
      return Result.new(status: :balance_unknown, balance: nil, entries: [], not_assessed: []) if balance.nil?

      deferred_at = latest_deferral_times(referrals)
      entries = []
      not_assessed = []

      referrals.each do |referral|
        reason = not_assessed_reason(referral)
        if reason
          not_assessed << NotAssessed.new(referral: referral, reason: reason)
        elsif BigDecimal(referral.estimated_cost_cents) / 100 <= balance
          entries << build_entry(referral, deferred_at[referral.id])
        end
      end

      entries.sort_by! { |entry| sort_key(entry) }
      attach_offers(entries, balance)
      Result.new(status: :produced, balance: balance, entries: entries, not_assessed: not_assessed)
    end

    def locked_deferred_referrals
      scope = PrcReferral.where(status: "deferred")
      scope = scope.where(facility_identifier: facility) if facility
      scope.order(:id).lock("FOR UPDATE").to_a
    end

    def latest_deferral_times(referrals)
      Determination
        .where(determinable_type: PrcReferral.polymorphic_name, determinable_id: referrals.map(&:id), outcome: "deferred")
        .group(:determinable_id)
        .maximum(:determined_at)
    end

    def not_assessed_reason(referral)
      cents = referral.estimated_cost_cents
      return "cost_not_recorded" if cents.nil? || cents <= 0

      "currency_not_comparable" unless referral.currency_iso == COMPARABLE_CURRENCY
    end

    def build_entry(referral, deferred_at)
      priority = recorded_priority(referral)
      Entry.new(referral: referral, medical_priority: priority, deferred_at: deferred_at,
                reason: (PRIORITY_NOT_RECORDED unless priority))
    end

    def recorded_priority(referral)
      priority = referral.read_attribute(:medical_priority)
      priority if priority.to_i >= 1
    end

    # What an offer shows staff; it is current while these equal the referral's.
    def current_facts(referral, deferred_at)
      { facility_identifier: referral.facility_identifier, estimated_cost_cents: referral.estimated_cost_cents,
        currency_iso: referral.currency_iso, medical_priority: recorded_priority(referral), deferred_at: deferred_at }
    end

    def facts_match?(offer, facts)
      facts.all? { |column, value| offer.public_send(column) == value }
    end

    # Recorded priority ascending, then deferred_at (unknown last), then id.
    def sort_key(entry)
      [ entry.medical_priority ? 0 : 1, entry.medical_priority.to_i,
        entry.deferred_at ? 0 : 1, entry.deferred_at.to_r, entry.referral.id ]
    end

    # The latest offer (highest id) in this fund is reused only while it has
    # no outcome and still shows the referral's current facts.
    # previous_outcome is the latest decided offer in any fund.
    def attach_offers(entries, balance)
      offers = DeferredReviewOffer.includes(:outcome)
        .where(prc_referral_id: entries.map { |entry| entry.referral.id })
        .order(:id).group_by(&:prc_referral_id)

      entries.each do |entry|
        history = offers.fetch(entry.referral.id, [])
        latest = history.reverse.find { |offer| offer.fund_identifier == facility }
        facts = current_facts(entry.referral, entry.deferred_at)
        entry.previous_outcome = history.reverse.find(&:outcome)&.outcome&.outcome
        reusable = latest && latest.outcome.nil? && facts_match?(latest, facts)
        entry.offer = reusable ? latest : create_offer(entry, facts, balance)
      end
    end

    def create_offer(entry, facts, balance)
      DeferredReviewOffer.create!(
        **facts,
        tenant_identifier: tenant,
        fund_identifier: facility,
        prc_referral_id: entry.referral.id,
        balance_cents: (balance * 100).floor,
        reason: entry.reason,
        offered_at: Time.current
      )
    end

    def guard_referral_scope!(referral)
      raise CrossTenantAccessError, "referral not found for this tenant" if referral.nil?
      return if facility.nil? || referral.facility_identifier == facility

      raise CrossTenantAccessError, "referral facility does not match service facility"
    end

    def guard_current_offer!(offer, referral)
      newer = DeferredReviewOffer.where(prc_referral_id: referral.id, fund_identifier: offer.fund_identifier)
        .where("id > ?", offer.id).exists?
      facts = current_facts(referral, latest_deferral_times([ referral ])[referral.id])
      return if !newer && facts_match?(offer, facts)

      raise StaleOfferError, "deferred review offer no longer matches the referral"
    end
  end
end
