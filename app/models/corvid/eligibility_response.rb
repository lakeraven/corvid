# frozen_string_literal: true

module Corvid
  # One parsed 271 eligibility response, stored as a vault token for the
  # response body. Append-only: a persisted row is readonly, so save, update,
  # destroy, and destroy! raise ActiveRecord::ReadOnlyRecord (Rails checks
  # readonly? before writing or deleting). A later response is a new row.
  #
  # The engine does not store the 271 body. member_identifier is filtered
  # from inspect.
  class EligibilityResponse < ::ActiveRecord::Base
    self.table_name = "corvid_eligibility_responses"

    include TenantScoped

    self.filter_attributes += [ :member_identifier ]

    validates :member_identifier, :payer_identifier, :response_token, :responded_at, presence: true

    def readonly?
      persisted? || super
    end
  end
end
