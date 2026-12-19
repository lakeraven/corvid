# frozen_string_literal: true

module Corvid
  # corvid#1004: the only writer of return items and their status trail.
  #
  # record! creates an item and its first event; transition! appends the next
  # event. Both enforce the transition table and the receipt rule (through the
  # event's validations) and write atomically: any failure writes nothing.
  # Keyword arguments are explicit, so an identifier VALUE passed by mistake
  # (patient_name:, date_of_birth:) raises ArgumentError instead of being
  # stored or ignored (ADR 0003).
  #
  # Nothing here reads or needs PRC eligibility, authorization or status, and
  # recording a return item never changes the referral's fulfilment.
  class ReferralReturnItems
    class InvalidTransition < StandardError; end

    FIRST_STATUSES = %w[expected received rejected].freeze

    TRANSITIONS = {
      "expected" => %w[received rejected],
      "received" => %w[accepted rejected],
      "accepted" => %w[completed],
      "completed" => [],
      "rejected" => []
    }.freeze

    class << self
      def record!(referral, kind:, source_channel:, status:, occurred_at:, actor_identifier:,
                  source_document_token: nil, match_identifier_kinds: [], rejection_reason: nil)
        if ReferralReturnItemEvent::STATUSES.include?(status) && !FIRST_STATUSES.include?(status)
          raise InvalidTransition, "a return item cannot start as #{status}"
        end

        ReferralReturnItem.transaction do
          item = ReferralReturnItem.create!(
            referral: referral,
            facility_identifier: referral&.facility_identifier,
            kind: kind,
            source_channel: source_channel,
            recorded_by_identifier: actor_identifier
          )
          item.events.create!(
            facility_identifier: item.facility_identifier,
            status: status,
            occurred_at: occurred_at,
            actor_identifier: actor_identifier,
            source_document_token: source_document_token,
            match_identifier_kinds: match_identifier_kinds,
            rejection_reason: rejection_reason
          )
          item
        end
      end

      def transition!(item, to:, occurred_at:, actor_identifier:,
                      source_document_token: nil, match_identifier_kinds: [], rejection_reason: nil)
        ReferralReturnItem.transaction do
          # The item row is immutable, so the lock serialises appends without
          # any UPDATE following it. The latest event is read after the lock.
          item.lock!
          latest = latest_event(item)
          from = latest&.status
          unless TRANSITIONS.fetch(from, []).include?(to)
            raise InvalidTransition, "a return item cannot move from #{from || 'no status'} to #{to}"
          end
          if occurred_at && occurred_at < latest.occurred_at
            raise InvalidTransition, "occurred_at is earlier than the item's latest event"
          end

          ReferralReturnItemEvent.create!(
            referral_return_item: item,
            facility_identifier: item.facility_identifier,
            status: to,
            occurred_at: occurred_at,
            actor_identifier: actor_identifier,
            source_document_token: source_document_token,
            match_identifier_kinds: match_identifier_kinds,
            rejection_reason: rejection_reason
          )
        end
      end

      # The latest event's status by id; nil only for an item with no event,
      # which record! never leaves behind.
      def status(item)
        latest_event(item)&.status
      end

      def received_at(item)
        ReferralReturnItemEvent.where(referral_return_item_id: item.id, status: "received").order(:id).first&.occurred_at
      end

      private

      def latest_event(item)
        ReferralReturnItemEvent.where(referral_return_item_id: item.id).order(id: :desc).first
      end
    end
  end
end
