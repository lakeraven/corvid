# frozen_string_literal: true

module Corvid
  # A channel-agnostic patient notification for a PRC referral that is
  # submitted, approved, denied, or needs documents (corvid#1215, part of
  # #916). The emitter, delivery, channels, and preferences are later slices.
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

    # Denial-only and documentation-only fields stay off other kinds. That
    # they are present on their own kind is enforced by the database check
    # constraints (corvid_patient_notifications_*_fields_check), not here.
    with_options unless: -> { kind == "referral_denied" } do
      validates :explanation_token, absence: true
      validates :appeal_info, absence: true
    end

    with_options unless: -> { kind == "documentation_needed" } do
      validates :documentation_request_identifier, absence: true
      validates :document_types, absence: true
    end
  end
end
