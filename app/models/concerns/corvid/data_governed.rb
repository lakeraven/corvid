# frozen_string_literal: true

module Corvid
  # One data-governance row on a case or a PRC referral.
  #
  # has_one has no +dependent+ option. Building a replacement nullifies the
  # existing row's foreign key and saves it; that save fails validation and
  # raises ActiveRecord::RecordNotSaved, so the original row stays. Cleanup
  # runs in +after_destroy+, still inside the destroy transaction, and only
  # once the parent row is actually deleted. A destroy refused by
  # +restrict_with_error+, or any aborted +before_destroy+, never removes
  # the governance row. A case destroy still cascades through its referrals
  # and their rows. The callback queries by this record's own tenant and
  # polymorphic name, unscoped, so a row created after the association was
  # read as nil is still removed.
  module DataGoverned
    extend ActiveSupport::Concern

    included do
      has_one :data_governance, as: :governable, class_name: "Corvid::DataGovernance"
      after_destroy :destroy_data_governance_row
    end

    private

    def destroy_data_governance_row
      Corvid::DataGovernance.unscoped.where(
        tenant_identifier: tenant_identifier,
        governable_type: self.class.polymorphic_name,
        governable_id: id
      ).find_each(&:destroy!)
    end
  end
end
