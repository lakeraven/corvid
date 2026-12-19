# frozen_string_literal: true

module Corvid
  # corvid#1004: the only writer of return items and their status trail.
  #
  # record! creates an item and its first event; transition! appends the next
  # event. Both enforce the transition table and the receipt rule (through the
  # event's validations) and write atomically: any failure writes nothing.
  # Keyword arguments are explicit, so an identifier VALUE passed by mistake
  # (patient_name:, date_of_birth:) raises ArgumentError instead of being
  # stored or ignored (ADR 0003). A status outside the known lists raises
  # InvalidTransition without echoing the value passed.
  #
  # The database enforces the evidence on each event but not the order of
  # events, so the read side checks the whole trail: an item with no events,
  # an event under another tenant or facility than the item, a first status outside
  # FIRST_STATUSES, a step outside TRANSITIONS or a step dated earlier than
  # the one before it raises IndeterminateTrail (could not determine) rather
  # than answering. transition! refuses to append to such a trail too. The
  # trail is always read uncached, so a query cache cannot decide an answer
  # or an append from rows read before another connection committed. Items are re-found through the tenant default
  # scope, so another tenant's item raises RecordNotFound, and anything that
  # is not a ReferralReturnItem raises ArgumentError. record! raises
  # ArgumentError, writing nothing, for anything that is not an instance of a
  # class in ReferralReturnItem::REFERRAL_TYPES, and copies the referral's
  # facility onto the item and its first event.
  #
  # Nothing here reads or needs PRC eligibility, authorization or status, and
  # recording a return item never changes the referral's fulfilment.
  class ReferralReturnItems
    class InvalidTransition < StandardError; end
    class IndeterminateTrail < StandardError; end

    FIRST_STATUSES = %w[expected received rejected].freeze

    # Current statuses at which the item counts as having arrived.
    RECEIVED_STATUSES = %w[received accepted completed].freeze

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
        status = status.to_s
        unless FIRST_STATUSES.include?(status)
          raise InvalidTransition, "a return item must start as one of #{FIRST_STATUSES.join(', ')}"
        end

        require_referral!(referral)
        match_identifier_kinds = Array(match_identifier_kinds)

        ReferralReturnItem.transaction do
          item = ReferralReturnItem.create!(
            referral: referral,
            facility_identifier: referral.facility_identifier,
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
        require_return_item!(item)
        to = to.to_s
        raise InvalidTransition, "the target is not a return item status" unless ReferralReturnItemEvent::STATUSES.include?(to)

        match_identifier_kinds = Array(match_identifier_kinds)

        # Uncached, so a query cache never hands back a trail read before the
        # lock was taken and a step committed meanwhile is always seen.
        ReferralReturnItem.uncached do
          ReferralReturnItem.transaction do
            # The item row is immutable, so the lock serialises appends without
            # any UPDATE following it. The trail is read after the lock.
            item = ReferralReturnItem.lock.find(item.id)
            latest = legal_trail(item).last
            unless TRANSITIONS.fetch(latest.status).include?(to)
              raise InvalidTransition, "a return item cannot move from #{latest.status} to #{to}"
            end

            event = ReferralReturnItemEvent.new(
              referral_return_item: item,
              facility_identifier: item.facility_identifier,
              status: to,
              occurred_at: occurred_at,
              actor_identifier: actor_identifier,
              source_document_token: source_document_token,
              match_identifier_kinds: match_identifier_kinds,
              rejection_reason: rejection_reason
            )
            if event.occurred_at_time? && event.occurred_at < latest.occurred_at
              raise InvalidTransition, "occurred_at is earlier than the item's latest event"
            end

            event.save!
            event
          end
        end
      end

      # The latest event's status, only for a legal trail.
      def status(item)
        receipt_facts(item).first
      end

      # When the item was received, or nil unless it currently stands in
      # RECEIVED_STATUSES (a received item later rejected is nil).
      def received_at(item)
        receipt_facts(item).last
      end

      # [status, received_at] from one uncached read of the item's legal
      # trail, so the two answers always describe the same committed trail.
      # An item whose referral is missing, or whose facility is not its
      # referral's, raises IndeterminateTrail.
      def receipt_facts(item)
        require_return_item!(item)
        events = ReferralReturnItem.uncached do
          current_item = ReferralReturnItem.find(item.id)
          require_referral_facility!(current_item)
          legal_trail(current_item)
        end
        current = events.last.status
        received_at =
          if RECEIVED_STATUSES.include?(current)
            events.find { |event| event.status == "received" }&.occurred_at
          end
        [ current, received_at ]
      end

      private

      def require_return_item!(item)
        raise ArgumentError, "not a return item" unless item.is_a?(ReferralReturnItem)
      end

      def require_referral!(referral)
        raise ArgumentError, "not a referral" unless ReferralReturnItem.referral?(referral)
      end

      # The referral is read unscoped by id so a missing row is told apart
      # from another tenant's; either way the item cannot be answered for.
      def require_referral_facility!(item)
        unless ReferralReturnItem::REFERRAL_TYPES.include?(item.referral_type)
          raise IndeterminateTrail, "return item #{item.id} has an unknown referral type"
        end

        referral = item.referral_type.constantize.unscoped.find_by(id: item.referral_id)
        raise IndeterminateTrail, "return item #{item.id} has no referral" if referral.nil?
        return if referral.facility_identifier == item.facility_identifier

        raise IndeterminateTrail, "return item #{item.id} is under another facility than referral #{referral.id}"
      end

      # The item's events by id, uncached and across tenants so a stray row
      # cannot hide, raising IndeterminateTrail if any event is under another
      # tenant or facility than the item, or unless they start in FIRST_STATUSES, every
      # step is in TRANSITIONS and no step's occurred_at is earlier than the
      # step before it (equal is allowed). Messages carry ids and status
      # codes only.
      def legal_trail(item)
        events = ReferralReturnItemEvent.uncached do
          ReferralReturnItemEvent.unscoped.where(referral_return_item_id: item.id).order(:id).to_a
        end
        raise IndeterminateTrail, "return item #{item.id} has no events" if events.empty?

        foreign = events.find { |event| event.tenant_identifier != item.tenant_identifier }
        if foreign
          raise IndeterminateTrail, "return item #{item.id} has event #{foreign.id} under another tenant"
        end

        stray = events.find { |event| event.facility_identifier != item.facility_identifier }
        if stray
          raise IndeterminateTrail, "return item #{item.id} has event #{stray.id} under another facility"
        end

        first = events.first
        unless FIRST_STATUSES.include?(first.status)
          raise IndeterminateTrail, "return item #{item.id} starts at #{first.status} (event #{first.id})"
        end

        events.each_cons(2) do |from, to|
          unless TRANSITIONS.fetch(from.status, []).include?(to.status)
            raise IndeterminateTrail,
                  "return item #{item.id} moves from #{from.status} (event #{from.id}) to #{to.status} (event #{to.id})"
          end
          next unless to.occurred_at < from.occurred_at

          raise IndeterminateTrail,
                "return item #{item.id} has event #{to.id} dated earlier than event #{from.id}"
        end
        events
      end
    end
  end
end
