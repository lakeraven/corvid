# frozen_string_literal: true

module PayerEnrollmentTestSupport
  class RecordingPayerEnrollmentReader
    attr_reader :payers_calls, :status_calls

    def initialize(payers_list: nil, payers_proc: nil, status_proc: nil)
      @payers_list = payers_list
      @payers_proc = payers_proc
      @status_proc = status_proc
      @payers_calls = []
      @status_calls = []
    end

    def payers(tenant:)
      @payers_calls << { tenant: tenant }
      if @payers_proc
        @payers_proc.call(tenant: tenant)
      else
        @payers_list
      end
    end

    def status(tenant:, payer:, transaction_type:)
      @status_calls << { tenant: tenant, payer: payer, transaction_type: transaction_type }
      if @status_proc
        @status_proc.call(tenant: tenant, payer: payer, transaction_type: transaction_type)
      else
        "UNKNOWN"
      end
    end
  end
end
