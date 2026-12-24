# frozen_string_literal: true

module Corvid
  # A request to review the denial of a PRC referral: reconsideration (only with
  # new information), then an Area or program director appeal, then an IHS
  # Director appeal, each opening only once the previous level was affirmed.
  # Grounds are kept as a vault token; the referral's status never changes. The
  # deadline is 30 days from receipt of the prior notice; unknown is never late.
  class Appeal < ::ActiveRecord::Base
    self.table_name = "corvid_appeals"

    include TenantScoped
    include AppealRecord

    # Same set as corvid_appeals_level_check, in the order they are offered.
    LEVELS = %w[reconsideration area_appeal director_appeal].freeze
    NEXT_LEVEL = { "reconsideration" => "area_appeal", "area_appeal" => "director_appeal" }.freeze
    RESPONSE_WINDOW_DAYS = 30

    class NotAvailableError < StandardError; end

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
    has_one :decision, class_name: "Corvid::AppealDecision", inverse_of: :appeal

    before_validation :fill_from_context, on: :create

    validates :level, inclusion: { in: LEVELS }
    validates :received_on, :recorded_by_identifier, presence: true
    validate :new_information_boolean, :prior_notice_not_after_received
    validate { validate_dates(:received_on, :prior_notice_received_on) }
    validate { same_tenant(:prc_referral) }
    validate :level_follows_sequence, on: :create

    class << self
      def request!(referral, received_on:, recorded_by_identifier:, prior_notice_received_on: nil,
                   new_information: false, grounds: nil)
        transaction do
          locked = lock_referral!(referral)
          level = available_level(locked, new_information)
          raise NotAvailableError, "no appeal is available for this referral" unless level

          appeal = new(prc_referral: locked, level: level, received_on: received_on,
                       prior_notice_received_on: prior_notice_received_on,
                       new_information: new_information, recorded_by_identifier: recorded_by_identifier)
          appeal.validate!
          appeal.grounds_token = grounds.presence &&
            Corvid.vault_text_gateway.store(case_token: locked.case_id.to_s, kind: :reason, text: grounds)
          appeal.tap(&:save!)
        end
      end

      # A fresh copy read under a row lock, never the caller's stale object.
      def lock_referral!(referral)
        uncached { Corvid::PrcReferral.lock.find(referral.id) }
      end

      # The level the next request opens, or nil. Read from the database.
      def available_level(referral, new_information)
        next_level_after_latest(referral.id, new_information).first if referral.status == "denied"
      end

      # [level the next request opens or nil, decision on the latest appeal or nil].
      # Reconsideration comes first only when new_information is literally true.
      def next_level_after_latest(prc_referral_id, new_information)
        uncached do
          latest = where(prc_referral_id: prc_referral_id).order(:id).last
          next [ new_information == true ? "reconsideration" : "area_appeal", nil ] if latest.nil?

          decision = Corvid::AppealDecision.find_by(appeal_id: latest.id)
          [ (NEXT_LEVEL[latest.level] if decision&.outcome == "affirmed"), decision ]
        end
      end
    end

    def decide!(outcome:, decided_on:, decided_by_identifier:)
      self.class.transaction do
        status = self.class.locked_referral_status(prc_referral_id)
        raise NotAvailableError, "the referral is no longer denied" unless status == "denied"

        Corvid::AppealDecision.create!(
          appeal: self, outcome: outcome, decided_on: decided_on, decided_by_identifier: decided_by_identifier
        )
      end
    end

    def deadline_on = prior_notice_received_on && (prior_notice_received_on + RESPONSE_WINDOW_DAYS)
    def deadline_status = deadline_on ? "determined" : "could_not_determine"

    # nil when the deadline could not be determined: unknown is not late.
    def late? = (received_on > deadline_on if deadline_on && received_on)

    private

    def referral_id_for_lock = prc_referral_id

    def fill_from_context
      self.new_information = false if new_information_came_from_user? && new_information_before_type_cast.nil?
      self.facility_identifier = prc_referral.facility_identifier if prc_referral
    end

    # Only a real boolean answers it; ActiveRecord would cast "yes" or 1.
    def new_information_boolean
      raw = new_information_before_type_cast
      errors.add(:new_information, "must be true or false") if new_information_came_from_user? && ![ true, false ].include?(raw)
    end

    def prior_notice_not_after_received
      return unless received_on && prior_notice_received_on && prior_notice_received_on > received_on

      errors.add(:prior_notice_received_on, "cannot be after received_on")
    end

    def level_follows_sequence
      return if prc_referral_id.nil?

      expected, decision = self.class.next_level_after_latest(prc_referral_id, new_information_before_type_cast)
      errors.add(:level, "is not the next available level") unless expected && level == expected
      %i[received_on prior_notice_received_on].each do |attr|
        errors.add(attr, "cannot be before the prior decision") if decision && self[attr] && self[attr] < decision.decided_on
      end
    end
  end
end
