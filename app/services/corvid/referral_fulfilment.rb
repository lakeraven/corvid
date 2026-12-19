# frozen_string_literal: true

module Corvid
  # corvid#595: fulfilment facts — did the referred care actually happen —
  # originate OUTSIDE this engine (the receiving specialist, or the
  # patient confirming the appointment). This service is the only writer
  # of Corvid::ReferralFulfilmentReport rows, and the only thing that may
  # answer "is this referral billable for delivered care". Nothing here
  # ever infers, synthesizes, or defaults a fulfilment fact: no report
  # means "awaiting_report", full stop, not "assume delivered" and not
  # "assume not delivered".
  #
  # Per ADR 0005, adapter access would normally be injected; this service
  # only reaches the adapter for the vault token round-trip (store_text /
  # fetch_text), which — like PrcReferral's reason/rationale tokens —
  # uses the Corvid.adapter global directly rather than per-instance
  # injection, since there's no per-call adapter swap requirement here.
  class ReferralFulfilment
    # Current return-item statuses that count as the item having arrived.
    RETURN_ITEM_RECEIVED_STATUSES = Corvid::ReferralReturnItems::RECEIVED_STATUSES

    ReturnItemReceipt = Data.define(:label, :received_at) do
      def received?
        label == "received"
      end
    end

    class << self
      # Record one external report. Each call appends a row; it never
      # overwrites or merges with a prior report — the full reporting
      # history stays auditable, and #status always reflects whichever
      # report is most recent by reported_at.
      def record_external_report!(referral, source:, outcome:, reported_at:, detail: nil)
        Corvid::ReferralFulfilmentReport.create!(
          tenant_identifier: referral.tenant_identifier,
          facility_identifier: referral.facility_identifier,
          prc_referral: referral,
          source: source,
          outcome: outcome,
          reported_at: reported_at,
          detail_token: store_detail(referral, detail)
        )
      end

      def latest_report(referral)
        referral.fulfilment_reports.reverse_chronological.first
      end

      # "awaiting_report" — not "pending", "scheduled", or any inferred
      # in-between — is the only status a referral has until an external
      # report names one of the two real outcomes.
      def status(referral)
        latest_report(referral)&.outcome || "awaiting_report"
      end

      def billable_for_delivered_care?(referral)
        status(referral) == "delivered"
      end

      # Structural guarantee, not a computed check: a claim's existence,
      # status, or payer response is never read by #status or anywhere
      # else in this class. This method exists so the inversion #595
      # closes has an explicit assertion point instead of being "true by
      # the absence of code that would do it".
      def inferred_from_claim?(_referral, _claim_submission)
        false
      end

      # Normalized reason tokens for every not_delivered report, derived
      # from the reported detail text (e.g. "No-show cited" ->
      # "no_show_cited"). This is normalization of what was explicitly
      # reported, not inference of a new fact — the raw text stays
      # available via ReferralFulfilmentReport#detail.
      def not_delivered_reasons(referral)
        referral.fulfilment_reports.not_delivered.chronological.filter_map do |report|
          slugify(report.detail)
        end
      end

      # corvid#1004: the orders and documents the outside provider sent back
      # for the referral, oldest first. Return items never move #status.
      # The referral is re-found through the tenant scope; its items are then
      # read across tenants so a stray row cannot hide, and an item under
      # another tenant or facility than the referral raises
      # ReferralReturnItems::IndeterminateTrail (ids only). Anything that is
      # not an instance of a class in ReferralReturnItem::REFERRAL_TYPES
      # raises ArgumentError. Every read is uncached, so a query cache never
      # answers from rows read before another connection committed.
      def return_items(referral)
        require_return_item_referral!(referral)

        Corvid::ReferralReturnItem.uncached do
          referral = tenant_referral(referral)
          items = Corvid::ReferralReturnItem.unscoped
                                            .where(referral_type: referral.class.polymorphic_name, referral_id: referral.id)
                                            .order(:id).to_a
          foreign = items.find { |item| item.tenant_identifier != referral.tenant_identifier }
          if foreign
            raise Corvid::ReferralReturnItems::IndeterminateTrail,
                  "referral #{referral.id} has return item #{foreign.id} under another tenant"
          end
          stray = items.find { |item| item.facility_identifier != referral.facility_identifier }
          if stray
            raise Corvid::ReferralReturnItems::IndeterminateTrail,
                  "referral #{referral.id} has return item #{stray.id} under another facility"
          end
          items
        end
      end

      # The one answer to "did the outside provider's <kind> arrive?" for
      # every asker. "received" only when an item of that kind currently
      # stands at received, accepted or completed, at the earliest such
      # received time; "expected, not received" when one is expected;
      # otherwise "not received". The referral is re-loaded through the
      # tenant default scope, so another tenant's referral raises
      # RecordNotFound (could not determine) rather than answering
      # "not received" (determined no). A kind outside
      # ReferralReturnItem::KINDS raises ArgumentError, and an item on the
      # referral under another tenant, or an item whose trail is empty, out
      # of order (by status or by time) or holds an event under another
      # tenant or facility raises ReferralReturnItems::IndeterminateTrail;
      # neither is answered. Anything that is not a referral raises
      # ArgumentError. Every read is uncached.
      # Each item's status and receipt time come from one read of its trail.
      def return_item_receipt(referral, kind:)
        require_return_item_referral!(referral)
        kind = kind.to_s if kind.is_a?(Symbol)
        raise ArgumentError, "kind is not a return item kind" unless Corvid::ReferralReturnItem::KINDS.include?(kind)

        facts = Corvid::ReferralReturnItem.uncached do
          items = return_items(referral).select { |item| item.kind == kind }
          items.map { |item| Corvid::ReferralReturnItems.receipt_facts(item) }
        end

        received_times = facts.filter_map do |status, received_at|
          received_at if RETURN_ITEM_RECEIVED_STATUSES.include?(status)
        end
        return ReturnItemReceipt.new(label: "received", received_at: received_times.min) if received_times.any?
        return ReturnItemReceipt.new(label: "expected, not received", received_at: nil) if facts.any? { |status, _| status == "expected" }

        ReturnItemReceipt.new(label: "not received", received_at: nil)
      end

      private

      def tenant_referral(referral)
        referral.class.find(referral.id)
      end

      def require_return_item_referral!(referral)
        raise ArgumentError, "not a referral" unless Corvid::ReferralReturnItem.referral?(referral)
      end

      def store_detail(referral, detail)
        return nil if detail.blank?

        Corvid.adapter.store_text(
          case_token: referral.case&.id&.to_s || "unknown",
          kind: :fulfilment_detail,
          text: detail
        )
      end

      def slugify(text)
        return nil if text.blank?

        text.to_s.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_+|_+\z/, "").presence
      end
    end
  end
end
