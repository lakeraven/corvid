# frozen_string_literal: true

module Corvid
  # A social care referral: one patient's need, from screening through close.
  # Codes only. Screen, identify a need, route to a community resource, record
  # the connection and the need outcome, then close.
  #
  # Separate from a PRC referral: no budget, no medical priority, and no
  # authorization.
  #
  # part2_restricted fails closed. It is true unless the need category is
  # present and is not a Part 2 possible category (behavioral health or
  # substance use treatment). An assigned flag is ignored, so a missing
  # category is never treated as safe to share.
  #
  # Nothing in this slice is disclosed outside the tenant. Routing a Part 2
  # possible referral to an outside organisation is refused until a consent
  # and disclosure decision exists, and this model makes no outside call.
  class SocialCareReferral < ::ActiveRecord::Base
    self.table_name = "corvid_social_care_referrals"

    include TenantScoped

    NEED_CATEGORIES = %w[housing food transportation behavioral_health substance_use_treatment].freeze
    PART2_POSSIBLE_CATEGORIES = %w[behavioral_health substance_use_treatment].freeze
    STATUSES = %w[screened need_identified routed outcome_recorded closed].freeze
    CONNECTION_OUTCOMES = %w[connected not_connected].freeze
    NEED_OUTCOMES = %w[met partially_met not_met not_determined].freeze
    CLOSURE_REASONS = %w[no_need_identified patient_declined no_resource_available loop_closed].freeze

    # no_need_identified only from screened. patient_declined and
    # no_resource_available from screened, need_identified, or routed.
    # loop_closed only from outcome_recorded. Closed is terminal.
    CLOSE_FROM = {
      "no_need_identified" => %w[screened].freeze,
      "patient_declined" => %w[screened need_identified routed].freeze,
      "no_resource_available" => %w[screened need_identified routed].freeze,
      "loop_closed" => %w[outcome_recorded].freeze
    }.freeze

    PART2_ROUTE_ERROR =
      "routing a Part 2 possible referral to an outside organisation " \
      "needs a consent decision not available in this slice"

    validates :patient_identifier, presence: true
    validates :status, inclusion: { in: STATUSES }
    validates :need_category, inclusion: { in: NEED_CATEGORIES }, allow_nil: true
    validates :connection_outcome, inclusion: { in: CONNECTION_OUTCOMES }, allow_nil: true
    validates :need_outcome, inclusion: { in: NEED_OUTCOMES }, allow_nil: true
    validates :closure_reason, inclusion: { in: CLOSURE_REASONS }, allow_nil: true
    validate :need_category_required_for_status
    validate :need_category_immutable
    validate :community_resource_absent_when_part2

    before_validation :fill_screened_status, on: :create
    before_validation :clear_blank_community_resource
    before_validation :derive_part2_restricted

    def identify_need!(category)
      errors.clear
      return refuse(:need_category, "can only be identified from screened") unless screened?

      value = code_in(category, NEED_CATEGORIES)
      return refuse(:need_category, code_message(category)) if value.nil?

      apply_transition(status: "need_identified", need_category: value)
    end

    def route!(identifier)
      errors.clear
      return refuse(:base, "can only route from need_identified") unless need_identified?
      return refuse(:base, PART2_ROUTE_ERROR) if part2_restricted

      value = stripped(identifier)
      return refuse(:community_resource_identifier, "can't be blank") if value.nil?

      apply_transition(status: "routed", community_resource_identifier: value, routed_at: Time.current)
    end

    def record_outcome!(connection:, need:)
      errors.clear
      return refuse(:base, "can only record an outcome from routed") unless routed?

      connection_value = code_in(connection, CONNECTION_OUTCOMES)
      need_value = code_in(need, NEED_OUTCOMES)
      return refuse_outcome(connection, connection_value, need, need_value) unless connection_value && need_value

      apply_transition(
        status: "outcome_recorded",
        connection_outcome: connection_value,
        need_outcome: need_value,
        outcome_recorded_at: Time.current
      )
    end

    def close!(reason)
      errors.clear
      value = code_in(reason, CLOSURE_REASONS)
      return refuse(:closure_reason, code_message(reason)) if value.nil?
      return refuse(:base, "cannot close from #{status}") unless CLOSE_FROM.fetch(value).include?(status)

      apply_transition(status: "closed", closure_reason: value, closed_at: Time.current)
    end

    private

    def screened?
      status == "screened"
    end

    def need_identified?
      status == "need_identified"
    end

    def routed?
      status == "routed"
    end

    def closed?
      status == "closed"
    end

    def fill_screened_status
      self.status = "screened" if status.blank?
    end

    def clear_blank_community_resource
      return unless community_resource_identifier.is_a?(String)
      return unless community_resource_identifier.strip.empty?

      self.community_resource_identifier = nil
    end

    # True unless the category is present and outside PART2_POSSIBLE_CATEGORIES.
    # Assigned values are overwritten, including an explicit false.
    def derive_part2_restricted
      shareable = need_category.present? && PART2_POSSIBLE_CATEGORIES.exclude?(need_category)
      self.part2_restricted = !shareable
    end

    # Mirrors corvid_social_care_referrals_need_category_required_check.
    # Closed may lack a category when the referral never left screened.
    def need_category_required_for_status
      return if screened? || closed?
      return if need_category.present?

      errors.add(:need_category, "must be set unless the referral is screened or closed")
    end

    def need_category_immutable
      return unless persisted? && will_save_change_to_need_category?
      return if attribute_in_database("need_category").nil?

      errors.add(:need_category, "cannot change once set")
    end

    def community_resource_absent_when_part2
      return unless part2_restricted
      return if community_resource_identifier.blank?

      errors.add(:community_resource_identifier, "cannot be set on a Part 2 referral")
    end

    def apply_transition(attrs)
      assign_attributes(attrs)
      return true if save

      restore_attributes
      false
    end

    def refuse(attribute, message)
      errors.add(attribute, message)
      false
    end

    def refuse_outcome(connection, connection_value, need, need_value)
      errors.add(:connection_outcome, code_message(connection)) if connection_value.nil?
      errors.add(:need_outcome, code_message(need)) if need_value.nil?
      false
    end

    def code_in(value, allowed)
      text = stripped(value)
      return if text.nil?
      return unless allowed.include?(text)

      text
    end

    def stripped(value)
      return unless value.is_a?(String)

      text = value.strip
      text.empty? ? nil : text
    end

    def code_message(value)
      stripped(value).nil? ? "can't be blank" : "is not included in the list"
    end
  end
end
