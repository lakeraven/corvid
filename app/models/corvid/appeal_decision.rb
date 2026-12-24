# frozen_string_literal: true

module Corvid
  # The decision on one appeal: affirmed (the denial stands) or reversed. One per
  # appeal (unique index), only while the referral is denied. The notice is stored
  # as rendered, so a template change never rewrites what was sent.
  class AppealDecision < ::ActiveRecord::Base
    self.table_name = "corvid_appeal_decisions"

    include TenantScoped
    include AppealRecord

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
    validate :decided_on_not_before_received
    validate { validate_dates(:decided_on) }
    validate { same_tenant(:appeal) }
    validate :appeal_not_already_decided, on: :create

    after_create :reset_appeal_decision
    after_rollback :reset_appeal_decision

    # The level the applicant may ask for next; nil once reversed or at the top.
    def next_level = (Corvid::Appeal::NEXT_LEVEL[appeal.level] if outcome == "affirmed" && appeal)

    # Date or YYYY-MM-DD; nil when the notice receipt date is unknown.
    def next_level_deadline(notice_received_on)
      received = notice_receipt_date(notice_received_on)
      received + Corvid::Appeal::RESPONSE_WINDOW_DAYS if next_level && received
    end

    # The stored notice, plus the next-level deadline when one is offered.
    def notice(received_on: nil)
      deadline = next_level_deadline(received_on)
      return notice_text unless next_level

      "#{notice_text.chomp}\nDeadline: #{deadline ? deadline.iso8601 : 'could not determine'}\n"
    end

    private

    def referral_id_for_lock = appeal&.prc_referral_id

    def notice_receipt_date(raw)
      date = self.class.parse_date(raw)
      raise ArgumentError, "the notice cannot be received before the decision" if date && decided_on && date < decided_on

      date
    end

    # The appeal's cached decision is re-read from the database next time.
    def reset_appeal_decision = appeal&.association(:decision)&.reset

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

    def decided_on_not_before_received
      return unless decided_on && appeal&.received_on && decided_on < appeal.received_on

      errors.add(:decided_on, "cannot be before the appeal was received")
    end

    def appeal_not_already_decided
      decided = appeal_id && self.class.uncached { self.class.exists?(appeal_id: appeal_id) }
      errors.add(:appeal, "has already been decided") if decided
    end
  end
end
