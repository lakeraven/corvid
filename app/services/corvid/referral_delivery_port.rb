# frozen_string_literal: true

require "digest"
require "uri"
require "uri/mailto"

module Corvid
  class ReferralDeliveryPort
    class Refused < StandardError; end

    REFUSED = "refused"
    REQUIRED_KEYS = %i[from sending_program contact link_url link_ttl].freeze
    PLAIN_ADDRESS = URI::MailTo::EMAIL_REGEXP
    REFERENCE = /\A[A-Za-z0-9_-]{1,64}\z/
    SINGLE_LINE = /\A[^\r\n]+\z/
    STALE_PENDING = 15.minutes

    class << self
      def deliver!(referral, channel: "email")
        Corvid::TenantContext.require_tenant!
        return if Corvid.configuration.provider_notice.nil?

        refuse! unless channel.to_s == "email"
        refuse! if PrcReferral.connection.open_transactions.positive?
        delivery, created, persisted = claim!(referral)
        created ? complete!(delivery, persisted) : delivery
      end

      def redeem!(token:, email:)
        Corvid::TenantContext.require_tenant!
        token_value = encoded_string(token)
        email_value = encoded_string(email)
        refuse! if token_value.nil? || email_value.nil?
        refuse! if token_value.strip.empty? || email_value.strip.empty?

        delivery = ReferralDelivery.find_by(token_digest: digest(token_value))
        refuse! if delivery.nil? || !authorized?(delivery.prc_referral)
        consume!(delivery, email_value)
      end

      def record_bounce!(message_id:)
        Corvid::TenantContext.require_tenant!
        normalized = normalize_message_id(message_id)
        delivery = ReferralDelivery.find_by(message_id: normalized) if normalized.present?
        return if delivery.nil?

        now = Time.current
        updated = ReferralDelivery.where(id: delivery.id, status: %w[pending sent])
          .update_all(status: "bounced", bounced_at: now, updated_at: now)
        updated == 1 ? delivery.reload : nil
      end

      private

      def claim!(referral)
        created = false
        delivery = nil
        persisted = nil
        PrcReferral.transaction do
          persisted = PrcReferral.lock.find_by(id: referral.respond_to?(:id) ? referral.id : nil)
          refuse! if persisted.nil?
          refuse! unless authorized?(persisted)
          delivery = active_delivery(persisted)
          if stale_pending?(delivery)
            interrupt!(delivery)
            delivery = nil
          end
          next if delivery

          delivery = ReferralDelivery.create!(
            prc_referral: persisted, facility_identifier: persisted.facility_identifier,
            channel: "email", status: "pending"
          )
          created = true
        end
        [ delivery, created, persisted ]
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
        mail = nil
        begin
          mail = ProviderNoticeMailer.with(
            to: contact, from: config[:from], sending_program: config[:sending_program],
            reference: reference, link: link
          ).notice
          mail.raise_delivery_errors = true
          persist_pending_message_id!(delivery, mail)
          mail.deliver_now
        rescue StandardError => error
          Rails.logger.warn(
            "ReferralDeliveryPort send failed error_class=#{error.class.name} " \
            "delivery_id=#{delivery.id}"
          )
          return fail!(delivery, "send_error")
        end
        return fail!(delivery, "deliveries_disabled") unless delivered?(mail)

        now = Time.current
        ReferralDelivery.where(id: delivery.id, status: "pending").update_all(
          status: "sent", message_id: mail.message_id, token_digest: digest(token),
          recipient_digest: recipient_digest(contact), expires_at: now + config[:link_ttl],
          sent_at: now, updated_at: now
        )
        delivery.reload
      end

      def persist_pending_message_id!(delivery, mail)
        mail.message.ready_to_send!
        message_id = normalize_message_id(mail.message_id)
        raise ArgumentError, "message_id" if message_id.blank?

        updated = ReferralDelivery.where(id: delivery.id, status: "pending").update_all(
          message_id: message_id, updated_at: Time.current
        )
        raise ArgumentError, "message_id" unless updated == 1
      end

      def delivered?(mail)
        mail.perform_deliveries && ProviderNoticeMailer.handed_to_delivery_method?(mail)
      end

      def fail!(delivery, code)
        now = Time.current
        ReferralDelivery.where(id: delivery.id, status: "pending").update_all(
          status: "failed", failure_code: code, updated_at: now
        )
        delivery.reload
      end

      def interrupt!(delivery)
        fail!(delivery, "interrupted")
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
        authorized_ids = PrcReferral.where(status: "authorized").select(:id)
        updated = ReferralDelivery.where(
          id: delivery.id, status: "sent", used_at: nil, recipient_digest: digest_value
        ).where("expires_at > ?", now)
          .where(prc_referral_id: authorized_ids)
          .update_all(used_at: now, updated_at: now)
        refuse! unless updated == 1

        delivery.reload
      end

      def active_delivery(referral)
        ReferralDelivery.where(prc_referral_id: referral.id, channel: "email")
          .where("status = ? OR (status = ? AND expires_at > ?)", "pending", "sent", Time.current)
          .order(:id).last
      end

      def stale_pending?(delivery)
        delivery.present? && delivery.status == "pending" && delivery.created_at < STALE_PENDING.ago
      end

      def authorized?(referral)
        referral.present? && referral.status.to_s == "authorized"
      end

      def encoded_string(value)
        text = value.is_a?(String) ? value : value.to_s
        return unless text.encoding.ascii_compatible? && text.valid_encoding?

        text
      rescue ArgumentError, EncodingError
        nil
      end

      def normalize_message_id(message_id)
        value = message_id.to_s
        return value[1..-2] if value.start_with?("<") && value.end_with?(">") && value.length >= 2

        value
      end

      def digest(value) = Digest::SHA256.hexdigest(value)
      def recipient_digest(email)
        return unless String === email

        normalized = email.strip.downcase(:ascii)
        digest(normalized) unless normalized.empty?
      end

      def refuse!
        raise Refused, REFUSED
      end
    end
  end
end
