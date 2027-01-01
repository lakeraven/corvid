# frozen_string_literal: true

module Corvid
  # PHI-free provider notice. Values arrive through +with+ params, never
  # action arguments. +deliver_mail+ only yields so the address and token
  # never reach the deliver.action_mailer payload or its logger.
  class ProviderNoticeMailer < ActionMailer::Base
    layout false

    class << self
      def deliver_mail(_mail)
        yield
      end

      def raise_delivery_errors
        true
      end

      def raise_delivery_errors=(_value)
        true
      end
    end

    def notice
      @sending_program = params[:sending_program]
      @reference = params[:reference]
      @link = params[:link]
      mail(
        to: params[:to],
        from: params[:from],
        subject: @sending_program
      ) do |format|
        format.text
      end
    end
  end
end
