# frozen_string_literal: true

module Corvid
  # Reader interface a real adapter implements. Callers pass tenant: explicitly
  # and do not read an ambient tenant.
  #
  #   payers(tenant:) -> Array of payer names
  #   status(tenant:, payer:, transaction_type:) -> status String
  #
  # The null reader means no enrollment source configured. payers is empty.
  # status is UNKNOWN, which means the enrollment could not be determined.
  class NullPayerEnrollmentReader
    def payers(tenant:)
      []
    end

    def status(tenant:, payer:, transaction_type:)
      PayerEnrollment::UNKNOWN
    end
  end
end
