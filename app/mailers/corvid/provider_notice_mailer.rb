# frozen_string_literal: true

module Corvid
  # PHI-free provider notice. Values arrive through +with+ params, never
  # action arguments. +deliver_mail+ only yields so the address and token
  # never reach the deliver.action_mailer payload or its logger.
  class ProviderNoticeMailer < ActionMailer::Base
    layout false

    self.raise_delivery_errors = true
    # Isolate from host ActionMailer::Base.rescue_from so a swallowed
    # delivery error cannot be recorded as sent.
    self.rescue_handlers = []

    HANDED_TO_DELIVERY = :@corvid_handed_to_delivery_method

    class << self
      # Mark the message only when delivery reaches this method. A
      # before_deliver abort or an around_deliver that does not yield
      # never calls here, so the port does not record sent.
      def deliver_mail(mail)
        mail.instance_variable_set(HANDED_TO_DELIVERY, true)
        yield
      end

      def handed_to_delivery_method?(mail)
        message = mail.respond_to?(:message) ? mail.message : mail
        message.instance_variable_get(HANDED_TO_DELIVERY) == true
      end
    end

    def notice
      @sending_program = params[:sending_program]
      @reference = params[:reference]
      @link = params[:link]
      mail(
        to: params[:to],
        from: params[:from],
        cc: nil,
        bcc: nil,
        reply_to: nil,
        subject: @sending_program
      ) do |format|
        format.text
      end
    end
  end
end
