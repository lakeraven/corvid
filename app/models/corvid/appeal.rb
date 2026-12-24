# frozen_string_literal: true

module Corvid
  # A request to review the denial of a PRC referral: reconsideration (only with
  # new information), then an Area or program director appeal, then an IHS
  # Director appeal, each opening only once the previous level was affirmed.
  # Append-only; grounds are kept as a vault token; the referral's status never
  # changes. The deadline is 30 days from receipt of the prior notice; with no
  # receipt date it could not be determined and the request is never late.
  class Appeal < ::ActiveRecord::Base
    self.table_name = "corvid_appeals"

    include TenantScoped

    # Same set as corvid_appeals_level_check, in the order they are offered.
    LEVELS = %w[reconsideration area_appeal director_appeal].freeze
    NEXT_LEVEL = { "reconsideration" => "area_appeal", "area_appeal" => "director_appeal" }.freeze
    RESPONSE_WINDOW_DAYS = 30
    # The only accepted date string; 02/01/2027 could be day- or month-first.
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/

    class NotAvailableError < StandardError; end

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
    has_one :decision, class_name: "Corvid::AppealDecision", inverse_of: :appeal

    before_validation :default_new_information, on: :create
    before_validation :copy_facility_from_referral, on: :create

    validates :level, inclusion: { in: LEVELS }
    validates :received_on, :recorded_by_identifier, presence: true
    validate :new_information_boolean, :dates_are_dates, :prior_notice_not_after_received,
             :prc_referral_in_same_tenant
    validate :referral_denied, :level_follows_sequence, on: :create

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }
    after_create_commit :record_provenance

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
          if grounds.present?
            appeal.grounds_token = Corvid.vault_text_gateway.store(
              case_token: locked.case_id.to_s, kind: :reason, text: grounds
            )
          end
          appeal.tap(&:save!)
        end
      end

      # A fresh copy read under a row lock, never the caller's stale object.
      def lock_referral!(referral)
        Corvid::PrcReferral.lock.find(referral.id)
      end

      # The level the next request opens, or nil. Read from the database.
      def available_level(referral, new_information)
        next_level_after_latest(referral.id, new_information).first if referral.status == "denied"
      end

      # [level the next request opens or nil, decision on the latest appeal or nil].
      # Reconsideration comes first only when new_information is literally true.
      def next_level_after_latest(prc_referral_id, new_information)
        latest = where(prc_referral_id: prc_referral_id).order(:id).last
        return [ new_information == true ? "reconsideration" : "area_appeal", nil ] if latest.nil?

        decision = Corvid::AppealDecision.find_by(appeal_id: latest.id)
        [ (NEXT_LEVEL[latest.level] if decision&.outcome == "affirmed"), decision ]
      end

      # A Date, or a strict YYYY-MM-DD string naming a real calendar day.
      def strict_date?(raw)
        return !raw.is_a?(::DateTime) if raw.is_a?(::Date)
        return false unless raw.is_a?(::String)

        match = ISO_DATE.match(raw)
        !match.nil? && ::Date.valid_civil?(match[:year].to_i, match[:month].to_i, match[:day].to_i)
      end
    end

    def decide!(outcome:, decided_on:, decided_by_identifier:)
      self.class.transaction do
        locked = self.class.lock_referral!(prc_referral)
        raise NotAvailableError, "the referral is no longer denied" unless locked.status == "denied"

        Corvid::AppealDecision.create!(
          appeal: self, outcome: outcome, decided_on: decided_on, decided_by_identifier: decided_by_identifier
        )
      end
    end

    def deadline_on = prior_notice_received_on && (prior_notice_received_on + RESPONSE_WINDOW_DAYS)
    def deadline_status = deadline_on ? "determined" : "could_not_determine"

    # nil when the deadline could not be determined: unknown is not late.
    def late?
      received_on > deadline_on if deadline_on && received_on
    end

    def readonly? = persisted? || super

    private

    def default_new_information
      self.new_information = false if new_information_came_from_user? && new_information_before_type_cast.nil?
    end

    def copy_facility_from_referral
      self.facility_identifier = prc_referral.facility_identifier if prc_referral
    end

    # Only a real boolean answers it; ActiveRecord would cast "yes" or 1.
    def new_information_boolean
      return unless new_information_came_from_user?

      raw = new_information_before_type_cast
      errors.add(:new_information, "must be true or false") unless raw == true || raw == false
    end

    def dates_are_dates
      %i[received_on prior_notice_received_on].each do |attr|
        raw = read_attribute_before_type_cast(attr)
        errors.add(attr, "is not a valid date") unless raw.nil? || self.class.strict_date?(raw)
      end
    end

    def prior_notice_not_after_received
      return unless received_on && prior_notice_received_on && prior_notice_received_on > received_on

      errors.add(:prior_notice_received_on, "cannot be after received_on")
    end

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier && prc_referral.tenant_identifier != tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end

    # Through the tenant scope: a referral that cannot be found is refused.
    def referral_denied
      status = prc_referral_id && Corvid::PrcReferral.where(id: prc_referral_id).pick(:status)
      errors.add(:prc_referral, "must be denied") unless status == "denied"
    end

    def level_follows_sequence
      return if prc_referral_id.nil?

      expected, decision = self.class.next_level_after_latest(prc_referral_id, new_information_before_type_cast)
      errors.add(:level, "is not the next available level") unless expected && level == expected
      dates_not_before_decision(decision) if decision
    end

    def dates_not_before_decision(decision)
      %i[received_on prior_notice_received_on].each do |attr|
        value = public_send(attr)
        errors.add(attr, "cannot be before the prior decision") if value && value < decision.decided_on
      end
    end

    def record_provenance
      Corvid.configuration.on_provenance&.call(
        target_type: "Corvid::Appeal", target_id: id.to_s, activity: "CREATE", recorded: Time.current
      )
    rescue => e
      Rails.logger.error("Provenance hook failed: #{Corvid.sanitize_phi(e.message)}")
    end
  end
end
