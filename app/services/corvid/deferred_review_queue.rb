# frozen_string_literal: true

module Corvid
  # Offers deferred referrals whose cost fits the remaining budget for
  # re-review, highest medical priority first, and records staff outcomes.
  # Never writes a referral or determination; reads only the stored
  # medical_priority (nil or below 1 is not recorded and sorts last). A
  # budget summary that is missing, unparseable, non-finite, or has no
  # positive total is :balance_unknown. Each cost is compared on its own.
  class DeferredReviewQueue
    include ExplicitTenantScope

    class NotDeferredError < StandardError; end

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
      balance = with_service_tenant { read_balance }
      return Result.new(status: :balance_unknown, balance: nil, entries: [], not_assessed: []) if balance.nil?

      with_service_tenant do
        PrcReferral.transaction { produce_within_transaction(balance) }
      end
    end

    # Only the passed offer's id is used; offer and referral are re-read.
    def record_outcome!(offer, outcome:, decided_by_identifier:)
      guard_ambient_tenant!
      with_service_tenant do
        PrcReferral.transaction do
          stored = DeferredReviewOffer.find_by(id: offer&.id)
          raise CrossTenantAccessError, "deferred review offer not found for this tenant" if stored.nil?

          referral = PrcReferral.lock("FOR UPDATE").find_by(id: stored.prc_referral_id)
          guard_offer_scope!(stored, referral)
          raise NotDeferredError, "referral is no longer deferred" unless referral.status == "deferred"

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
      return nil if total.nil? || remaining.nil? || total <= 0

      remaining
    rescue Corvid::Adapters::UnsupportedOperation
      nil
    end

    def exact_decimal(value)
      return nil unless value.is_a?(Numeric) || value.is_a?(String)
      decimal = BigDecimal(value.to_s)
      decimal.finite? ? decimal : nil
    rescue ArgumentError, TypeError
      nil
    end

    def produce_within_transaction(balance)
      referrals = locked_deferred_referrals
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
      priority = referral.read_attribute(:medical_priority)
      recorded = priority.to_i >= 1
      Entry.new(referral: referral, medical_priority: (priority if recorded), deferred_at: deferred_at,
                reason: (PRIORITY_NOT_RECORDED unless recorded))
    end

    # Recorded priority ascending, then deferred_at (unknown last), then id.
    def sort_key(entry)
      [ entry.medical_priority ? 0 : 1, entry.medical_priority.to_i,
        entry.deferred_at ? 0 : 1, entry.deferred_at.to_r, entry.referral.id ]
    end

    # Offers are tenant-scoped, so an open offer is reused whichever facility
    # scope created it. Latest is the highest id; it is open without an outcome.
    def attach_offers(entries, balance)
      offers = DeferredReviewOffer.includes(:outcome)
        .where(prc_referral_id: entries.map { |entry| entry.referral.id })
        .order(:id).group_by(&:prc_referral_id)

      entries.each do |entry|
        history = offers.fetch(entry.referral.id, [])
        latest = history.last
        entry.previous_outcome = history.reverse.find(&:outcome)&.outcome&.outcome
        entry.offer = latest && latest.outcome.nil? ? latest : create_offer(entry, balance)
      end
    end

    def create_offer(entry, balance)
      DeferredReviewOffer.create!(
        tenant_identifier: tenant,
        facility_identifier: entry.referral.facility_identifier,
        prc_referral_id: entry.referral.id,
        estimated_cost_cents: entry.referral.estimated_cost_cents,
        balance_cents: (balance * 100).floor,
        currency_iso: COMPARABLE_CURRENCY,
        medical_priority: entry.medical_priority,
        deferred_at: entry.deferred_at,
        reason: entry.reason,
        offered_at: Time.current
      )
    end

    def guard_offer_scope!(offer, referral)
      raise CrossTenantAccessError, "referral not found for this tenant" if referral.nil?
      return unless facility
      return if offer.facility_identifier == facility && referral.facility_identifier == facility

      raise CrossTenantAccessError, "deferred review offer facility does not match service facility"
    end
  end
end
