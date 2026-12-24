# frozen_string_literal: true

module Corvid
  # The decision on one appeal: affirmed (the denial stands) or reversed. One per
  # appeal (also a unique index); append-only. The notice is rendered once and
  # stored as written, so a template change never rewrites what was sent.
  class AppealDecision < ::ActiveRecord::Base
    self.table_name = "corvid_appeal_decisions"

    include TenantScoped

    # Same set as corvid_appeal_decisions_outcome_check.
    OUTCOMES = %w[affirmed reversed].freeze
    LEVEL_LABELS = {
      "reconsideration" => "Reconsideration",
      "area_appeal" => "Area or program director appeal",
      "director_appeal" => "IHS Director appeal"
    }.freeze
    NOTICE_TEMPLATE = "app/views/corvid/notices/appeals/decision.text.erb"

    # No inverse_of: an unsaved decision must never become appeal.decision.
    belongs_to :appeal, class_name: "Corvid::Appeal"

    before_validation :render_notice_text, on: :create

    validates :outcome, inclusion: { in: OUTCOMES }
    validates :decided_on, :decided_by_identifier, :notice_text, presence: true
    validate :decided_on_is_date, :decided_on_not_before_received, :appeal_in_same_tenant
    validate :appeal_not_already_decided, on: :create

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }
    after_create :reset_appeal_decision
    after_rollback :reset_appeal_decision
    after_create_commit :record_provenance

    # The level the applicant may ask for next; nil once reversed or at the top.
    def next_level
      Corvid::Appeal::NEXT_LEVEL[appeal.level] if outcome == "affirmed" && appeal
    end

    def next_level_deadline(notice_received_on)
      notice_received_on + Corvid::Appeal::RESPONSE_WINDOW_DAYS if next_level && notice_received_on
    end

    # The stored notice, plus the next-level deadline when one is offered.
    def notice(received_on: nil)
      return notice_text unless next_level

      unless received_on.nil? || Corvid::Appeal.strict_date?(received_on)
        raise ArgumentError, "received_on must be a Date or a YYYY-MM-DD string"
      end

      deadline = next_level_deadline(received_on && ::Date.iso8601(received_on.to_s))
      "#{notice_text.chomp}\nDeadline: #{deadline ? deadline.iso8601 : 'could not determine'}\n"
    end

    def readonly? = persisted? || super

    private

    # The appeal's cached decision is re-read from the database next time.
    def reset_appeal_decision
      appeal&.association(:decision)&.reset
    end

    def render_notice_text
      return unless appeal && OUTCOMES.include?(outcome)

      template = File.read(Corvid::Engine.root.join(NOTICE_TEMPLATE))
      self.notice_text = ERB.new(template, trim_mode: "-").result_with_hash(
        level_label: LEVEL_LABELS.fetch(appeal.level),
        outcome: outcome,
        next_level_label: next_level && LEVEL_LABELS.fetch(next_level),
        response_window_days: Corvid::Appeal::RESPONSE_WINDOW_DAYS
      )
    end

    def decided_on_is_date
      raw = decided_on_before_type_cast
      errors.add(:decided_on, "is not a valid date") unless raw.nil? || Corvid::Appeal.strict_date?(raw)
    end

    def decided_on_not_before_received
      return unless decided_on && appeal&.received_on && decided_on < appeal.received_on

      errors.add(:decided_on, "cannot be before the appeal was received")
    end

    def appeal_in_same_tenant
      return unless appeal && tenant_identifier && appeal.tenant_identifier != tenant_identifier

      errors.add(:appeal, "must belong to the same tenant")
    end

    def appeal_not_already_decided
      errors.add(:appeal, "has already been decided") if appeal_id && self.class.exists?(appeal_id: appeal_id)
    end

    def record_provenance
      Corvid.configuration.on_provenance&.call(
        target_type: "Corvid::AppealDecision", target_id: id.to_s, activity: "CREATE", recorded: Time.current
      )
    rescue => e
      Rails.logger.error("Provenance hook failed: #{Corvid.sanitize_phi(e.message)}")
    end
  end
end
