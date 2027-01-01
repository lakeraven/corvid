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

    class << self
      def deliver_mail(_mail)
        yield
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
