# frozen_string_literal: true

module Corvid
  # A channel-agnostic patient notification emitted when a PRC referral is
  # submitted, approved, denied, or needs documents (corvid#916). Delivery,
  # channels, and preferences are later slices.
  #
  # The record holds fixed template text, the referral status that
  # triggered it, and opaque tokens or codes only: never clinical text,
  # the patient's name or identifier, or free text from the referral. A
  # denial explanation is the vault token of the denied determination.
  #
  # The idempotency key is prc_referral:<id>:patient_notification:<kind>
  # (with :<request_identifier> appended for documentation_needed). The
  # unique index is the only guard. A uniqueness validation would add a
  # racy query before the insert, so this model does not declare one.
  class PatientNotification < ::ActiveRecord::Base
    self.table_name = "corvid_patient_notifications"

    include TenantScoped

    KINDS = %w[referral_submitted referral_approved referral_denied documentation_needed].freeze

    DOCUMENT_TYPES = %w[
      proof_of_residency
      proof_of_tribal_affiliation
      alternate_resource_determination
      insurance_card
      income_verification
    ].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    validates :kind, inclusion: { in: KINDS }
  end
end
