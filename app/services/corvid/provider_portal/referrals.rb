# frozen_string_literal: true

module Corvid
  module ProviderPortal
    # Receiving-organisation PRC referral operations. Views carry no patient data.
    # The audit row is durable before data is returned only when the host calls outside its own transaction.
    class Referrals
      include ExplicitTenantScope

      NOT_FOUND = "referral not found"
      KINDS = %w[consult_note discharge_summary].freeze
      ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/
      YEAR_RANGE = 1900..9999
      RESPONSES = { "accept" => "accepted", "decline" => "declined" }.freeze
      View = Data.define(:referral_id, :referral_identifier, :fulfilment_status,
                         :response, :appointment_on, :returned_items)
      Item = Data.define(:kind, :document_token)

      attr_reader :tenant, :facility, :network_provider_id, :user_identifier

      def initialize(tenant:, network_provider_id:, user_identifier:)
        raise MissingTenantContextError, "tenant is required" if tenant.blank?
        raise ArgumentError, "tenant must be a String" unless tenant.instance_of?(String)

        assign_explicit_scope!(tenant: tenant, facility: nil)
        raise ArgumentError, "network_provider_id must be an Integer" unless network_provider_id.instance_of?(Integer)
        raise ArgumentError, "user_identifier is invalid" unless ReferralFollowUp.identifier?(user_identifier)

        guard_ambient_tenant!
        @network_provider_id = network_provider_id
        @user_identifier = user_identifier
      end

      def list
        guard_ambient_tenant!
        in_portal do
          referrals = visible_relation.order(:id).to_a
          write_views!(referrals)
          referrals.map { |referral| view_for(referral) }
        end
      end

      def show(referral_id)
        guard_ambient_tenant!
        in_portal do
          referral = visible!(referral_id)
          write_event!(referral, "view")
          view_for(referral)
        end
      end

      def accept(referral_id, reason: nil)
        guard_ambient_tenant!
        require_reason!(reason) unless reason.nil?
        mutate(referral_id, "accept") { |r| write_event!(r, "accept", reason_token: store_reason(r, reason)) }
      end

      def decline(referral_id, reason:)
        guard_ambient_tenant!
        require_reason!(reason)
        mutate(referral_id, "decline") do |referral|
          report = record_report!(referral, "not_delivered", reason)
          write_event!(referral, "decline", reason_token: report.detail_token)
        end
      end

      def record_appointment(referral_id, on:)
        guard_ambient_tenant!
        date = parse_on!(on)
        mutate(referral_id, "appointment") { |r| write_event!(r, "appointment", occurred_on: date) }
      end

      def record_seen(referral_id, on:)
        guard_ambient_tenant!
        date = parse_on!(on)
        raise ArgumentError, "on cannot be after today" if date > Date.current

        mutate(referral_id, "seen") do |referral|
          record_report!(referral, "delivered")
          write_event!(referral, "seen", occurred_on: date)
        end
      end

      def attach_returned_item(referral_id, kind:, document_token:)
        guard_ambient_tenant!
        require_item!(kind, document_token)
        mutate(referral_id, "attach", document_token: document_token) { |r| write_event!(r, "attach", item_kind: kind, document_token: document_token) }
      end

      private

      def in_portal
        with_service_tenant { ensure_provider!; yield }
      end

      def mutate(referral_id, action, document_token: nil)
        in_portal do
          PrcReferral.transaction(requires_new: true) do
            referral = visible!(referral_id, lock: true)
            refuse_action!(referral, action, document_token: document_token)
            yield referral
            view_for(referral)
          end
        end
      end

      def ensure_provider!
        persisted = NetworkProvider.unscoped.where(id: network_provider_id).pick(:tenant_identifier)
        raise NotFound, NOT_FOUND unless persisted.present? && persisted == tenant
      end

      def visible_relation
        PrcReferral.joins(:referral_address).where(
          tenant_identifier: tenant, status: "authorized",
          corvid_referral_addresses: { tenant_identifier: tenant, network_provider_id: network_provider_id }
        )
      end

      def visible!(referral_id, lock: false)
        raise NotFound, NOT_FOUND unless referral_id.instance_of?(Integer)

        rel = visible_relation.where(id: referral_id)
        referral = (lock ? rel.lock : rel).first
        raise NotFound, NOT_FOUND unless referral&.status == "authorized"

        referral
      end

      def refuse_action!(referral, action, document_token: nil)
        events = org_events(referral)
        raise Refused, "referral already declined" if events.exists?(action: "decline")
        raise Refused, "referral already accepted" if action == "accept" && events.exists?(action: "accept")
        raise Refused, "referral already recorded as seen" if action == "seen" && events.exists?(action: "seen")
        raise Refused, "document already attached" if action == "attach" && events.exists?(action: "attach", document_token: document_token)
        raise Refused, "cannot record seen: referral already reported not delivered" if action == "seen" && ReferralFulfilment.status(referral) == "not_delivered"
        return unless action == "decline"

        raise Refused, "cannot decline: referral already recorded as seen" if events.exists?(action: "seen")
        raise Refused, "cannot decline: referral already reported delivered" if ReferralFulfilment.status(referral) == "delivered"
      end

      def write_views!(referrals)
        ProviderPortalEvent.transaction(requires_new: true) { referrals.each { |r| write_event!(r, "view") } }
      end

      def write_event!(referral, action, occurred_on: nil, item_kind: nil, document_token: nil, reason_token: nil)
        ProviderPortalEvent.create!(
          tenant_identifier: tenant, network_provider_id: network_provider_id,
          prc_referral_id: referral.id, user_identifier: user_identifier, action: action,
          occurred_on: occurred_on, item_kind: item_kind, document_token: document_token, reason_token: reason_token
        )
      end

      def view_for(referral)
        events = org_events(referral).where.not(action: "view").to_a
        last = events.reverse.find { |e| RESPONSES.key?(e.action) }
        View.new(referral_id: referral.id, referral_identifier: referral.referral_identifier,
                 fulfilment_status: ReferralFulfilment.status(referral), response: last && RESPONSES[last.action],
                 appointment_on: events.reverse.find { |e| e.action == "appointment" }&.occurred_on,
                 returned_items: events.filter_map { |e| Item.new(kind: e.item_kind, document_token: e.document_token) if e.action == "attach" })
      end

      def org_events(referral)
        ProviderPortalEvent.where(prc_referral_id: referral.id, network_provider_id: network_provider_id).order(:id)
      end

      def store_reason(referral, reason)
        return if reason.nil?

        VaultTextGateway.new.store(case_token: referral.case_id.to_s, kind: :reason, text: reason)
      end

      def record_report!(referral, outcome, detail = nil)
        ReferralFulfilment.record_external_report!(
          referral, source: "receiving_specialist", outcome: outcome, reported_at: Time.current, detail: detail
        )
      end

      def require_reason!(reason)
        ok = reason.instance_of?(String) && reason.valid_encoding? && !reason.blank?
        raise ArgumentError, "reason must be a non-blank String" unless ok
      end

      def require_item!(kind, document_token)
        raise ArgumentError, "kind is invalid" unless kind.instance_of?(String) && KINDS.include?(kind)
        raise ArgumentError, "document_token is invalid" unless ReferralFollowUp.vault_token?(document_token)
        raise ArgumentError, "document_token is not a document" unless document_token.start_with?("dc_")
      end

      def parse_on!(on)
        date = on if on.instance_of?(Date)
        unless date
          raise ArgumentError, "on is not a valid date" unless on.instance_of?(String) && on.valid_encoding? && ISO_DATE.match?(on)

          date = Date.iso8601(on)
        end
        raise ArgumentError, "on is not a valid date" unless YEAR_RANGE.cover?(date.year)

        date
      rescue Date::Error
        raise ArgumentError, "on is not a valid date"
      end
    end
  end
end
