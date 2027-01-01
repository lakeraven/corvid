# frozen_string_literal: true

require "digest"
require "uri"

module Corvid
  class ReferralDeliveryPort
    class Refused < StandardError; end

    REFUSED = "refused"
    REQUIRED_KEYS = %i[from sending_program contact link_url link_ttl].freeze
    PLAIN_ADDRESS = /\A[^\s,<>\r\n@]+@[^\s,<>\r\n@]+\z/
    REFERENCE = /\A[A-Za-z0-9_-]{1,64}\z/
    SINGLE_LINE = /\A[^\r\n]+\z/

    class << self
      def deliver!(referral, channel: "email")
        Corvid::TenantContext.require_tenant!
        return if Corvid.configuration.provider_notice.nil?

        refuse! unless channel.to_s == "email" && authorized?(referral)
        delivery, created = claim!(referral)
        created ? complete!(delivery, referral) : delivery
      end

      def redeem!(token:, email:)
        Corvid::TenantContext.require_tenant!
        refuse! if token.to_s.strip.empty? || email.to_s.strip.empty?

        delivery = ReferralDelivery.find_by(token_digest: digest(token.to_s))
        refuse! if delivery.nil? || !authorized?(delivery.prc_referral)
        consume!(delivery, email)
      end

      def record_bounce!(message_id:)
        Corvid::TenantContext.require_tenant!
        delivery = ReferralDelivery.find_by(message_id: message_id.to_s) if message_id.present?
        return if delivery.nil?

        now = Time.current
        updated = ReferralDelivery.where(id: delivery.id, status: "sent")
          .update_all(status: "bounced", bounced_at: now, updated_at: now)
        updated == 1 ? delivery.reload : nil
      end

      private

      def claim!(referral)
        created = false
        delivery = nil
        referral.with_lock do
          refuse! unless authorized?(referral.reload)
          delivery = active_delivery(referral)
          next if delivery

          delivery = ReferralDelivery.create!(
            prc_referral: referral, facility_identifier: referral.facility_identifier,
            channel: "email", status: "pending"
          )
          created = true
        end
        [ delivery, created ]
      end

      def complete!(delivery, referral)
        config = notice_config
        return fail!(delivery, "invalid_configuration") unless config

        contact = resolve_contact(config[:contact], referral)
        return fail!(delivery, contact) unless PLAIN_ADDRESS.match?(contact.to_s)

        reference = referral.referral_identifier.to_s
        return fail!(delivery, "unsafe_reference") unless REFERENCE.match?(reference)

        token = SecureRandom.urlsafe_base64(32)
        link = build_link(config[:link_url], token)
        return fail!(delivery, "invalid_link") if link.nil?
        return fail!(delivery, "deliveries_disabled") unless ProviderNoticeMailer.perform_deliveries

        send!(delivery, config, contact, reference, token, link)
      end

      def send!(delivery, config, contact, reference, token, link)
        mail = ProviderNoticeMailer.with(
          to: contact, from: config[:from], sending_program: config[:sending_program],
          reference: reference, link: link
        ).notice
        begin
          mail.deliver_now
        rescue StandardError
          return fail!(delivery, "send_error")
        end
        now = Time.current
        delivery.update!(
          status: "sent", message_id: mail.message_id, token_digest: digest(token),
          recipient_digest: recipient_digest(contact), expires_at: now + config[:link_ttl], sent_at: now
        )
        delivery
      end

      def fail!(delivery, code)
        delivery.update!(status: "failed", failure_code: code)
        delivery
      end

      def notice_config
        raw = Corvid.configuration.provider_notice
        return unless Hash === raw

        values = REQUIRED_KEYS.to_h { |key| [ key, raw[key] || raw[key.to_s] ] }
        return if values.value?(nil)
        return unless String === values[:from] && SINGLE_LINE.match?(values[:from])
        return unless String === values[:sending_program] && SINGLE_LINE.match?(values[:sending_program])
        return unless values[:contact].respond_to?(:call) && values[:link_url].respond_to?(:call)
        return unless ActiveSupport::Duration === values[:link_ttl] && values[:link_ttl].positive?

        values
      end

      def resolve_contact(resolver, referral)
        value = resolver.call(referral)
        return "no_contact" if value.nil? || value.blank?
        return "invalid_contact" unless String === value && PLAIN_ADDRESS.match?(value)

        value
      rescue StandardError
        "contact_lookup_failed"
      end

      def build_link(builder, token)
        url = builder.call(token: token, tenant: Corvid::TenantContext.current_tenant_identifier)
        return unless String === url && url.include?(token) && URI.parse(url).is_a?(URI::HTTPS)

        url
      rescue StandardError
        nil
      end

      def consume!(delivery, email)
        digest_value = recipient_digest(email)
        refuse! if digest_value.nil?

        now = Time.current
        updated = ReferralDelivery.where(
          id: delivery.id, status: "sent", used_at: nil, recipient_digest: digest_value
        ).where("expires_at > ?", now).update_all(used_at: now, updated_at: now)
        refuse! unless updated == 1

        delivery.reload
      end

      def active_delivery(referral)
        ReferralDelivery.where(prc_referral_id: referral.id, channel: "email")
          .where("status = ? OR (status = ? AND expires_at > ?)", "pending", "sent", Time.current)
          .order(:id).last
      end

      def authorized?(referral)
        referral.present? && referral.status.to_s == "authorized"
      end

      def digest(value) = Digest::SHA256.hexdigest(value)
      def recipient_digest(email)
        return unless String === email

        normalized = email.strip.downcase
        digest(normalized) unless normalized.empty?
      end

      def refuse!
        raise Refused, REFUSED
      end
    end
  end
end
