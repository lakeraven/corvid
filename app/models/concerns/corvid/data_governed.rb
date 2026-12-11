# frozen_string_literal: true

module Corvid
  # One data-governance row on a case or a PRC referral.
  #
  # has_one has no +dependent+ option. Building a replacement nullifies the
  # existing row's foreign key and saves it; that save fails validation and
  # raises ActiveRecord::RecordNotSaved, so the original row stays. Destroy
  # still removes the row, including when a case destroy cascades through
  # its referrals.
  module DataGoverned
    extend ActiveSupport::Concern

    included do
      has_one :data_governance, as: :governable, class_name: "Corvid::DataGovernance"
      before_destroy :destroy_data_governance_row
    end

    private

    def destroy_data_governance_row
      data_governance&.destroy!
    end
  end
end
