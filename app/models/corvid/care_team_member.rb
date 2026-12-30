# frozen_string_literal: true

module Corvid
  class CareTeamMember < Corvid::ApplicationRecord
    self.table_name = "corvid_care_team_members"

    COMMUNITY_HEALTH_REPRESENTATIVE = "community_health_representative"

    # Whether corvid could say a member is not a clinician. Corvid holds no
    # clinician vocabulary, so it never returns an outcome of :clinician; the
    # host decides clinician status for free-text roles.
    ClinicianDetermination = Data.define(:outcome, :reason) do
      def determined_not_clinician?
        :not_clinician.equal?(outcome)
      end

      def undetermined?
        :undetermined.equal?(outcome)
      end
    end

    belongs_to :care_team, class_name: "Corvid::CareTeam"

    validates :practitioner_identifier, presence: true
    validates :role, presence: true

    scope :active, -> { where(end_date: nil).or(where("end_date >= ?", Date.current)) }
    scope :inactive, -> { where("end_date < ?", Date.current) }
    scope :leads, -> { where(lead: true) }

    def active?
      end_date.nil? || end_date >= Date.current
    end

    def inactive?
      !active?
    end

    # Exact match only: near-misses such as "CHR" are not recognised.
    def community_health_representative?
      role == COMMUNITY_HEALTH_REPRESENTATIVE
    end

    def community_based?
      community_health_representative?
    end

    def clinician_determination
      if role.blank?
        ClinicianDetermination.new(outcome: :undetermined, reason: :missing_role)
      elsif community_health_representative?
        ClinicianDetermination.new(outcome: :not_clinician, reason: :community_health_representative)
      else
        ClinicianDetermination.new(outcome: :undetermined, reason: :role_not_classified)
      end
    end

    def practitioner
      Corvid.adapter.find_practitioner(practitioner_identifier)
    end
  end
end
