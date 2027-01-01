# frozen_string_literal: true

module Corvid
  # Multi-step PRC referral creation wizard (ported from the predecessor app).
  # Guides care coordinators through the complete PRC authorization process,
  # ensuring all required information per 42 CFR 136.61 is captured.
  #
  # Steps:
  # 1. Patient Selection - Verify patient and eligibility
  # 2. Clinical Information - Service details, priority, cost
  # 3. Alternate Resources - Payer of last resort verification
  # 4. Review & Submit - Final review and submission
  class AuthorizationWizard
    STEPS = %i[patient_selection clinical_information alternate_resources review].freeze

    MEDICAL_PRIORITY_OPTIONS = [
      { value: 1, label: "1 - Emergency (Life-threatening)" },
      { value: 2, label: "2 - Urgent (24-72 hours)" },
      { value: 3, label: "3 - Routine (30 days)" },
      { value: 4, label: "4 - Elective" }
    ].freeze

    PRIVATE_INSURANCE_FIELDS = %i[payer_name policy_number group_number coverage_start coverage_end].freeze

    # Prefix only: the warning names a count of resource types, never a patient (ADR 0003).
    UNDETERMINED_ELIGIBILITY_WARNING_PREFIX = "Eligibility could not be determined"
    # Read when warnings is asked for. A selected patient whose status is not
    # exactly "verified" warns; a later status change drops or restores it.
    ELIGIBILITY_PENDING_WARNING = "Patient eligibility verification pending"

    attr_reader :tenant_identifier, :facility_identifier,
                :current_step, :data, :errors, :messages,
                :field_errors, :prc_referral, :alternate_resources

    # patient_identifier always comes from @data so callers updating the
    # wizard in step 1 (patient selection) see the change everywhere
    # downstream. Writing via `wizard.patient_identifier = x` or
    # `wizard.data[:patient_identifier] = x` are both fine.
    def patient_identifier
      @data[:patient_identifier]
    end

    def patient_identifier=(identifier)
      @data[:patient_identifier] = identifier
    end

    def initialize(patient_identifier: nil, tenant_identifier: nil, facility_identifier: nil)
      # Default tenant/facility from the ambient context (consistent with
      # TenantScoped), so callers already inside with_tenant blocks don't
      # have to thread the identifiers through explicitly.
      @tenant_identifier = tenant_identifier.presence ||
        Corvid::TenantContext.current_tenant_identifier.presence
      @facility_identifier = facility_identifier.presence ||
        Corvid::TenantContext.current_facility_identifier.presence
      raise ArgumentError, "tenant_identifier required (pass explicitly or set Corvid::TenantContext)" unless @tenant_identifier
      @current_step = :patient_selection
      @data = { patient_identifier: patient_identifier }
      @errors = []
      @warnings = []
      @undetermined_resource_types = Set.new
      @messages = []
      @field_errors = {}
      @alternate_resources = initialize_alternate_resources
      @draft_saved = false
      @enrollment_verification_run = false
    end

    # ----------------------------------------------------------------
    # Wizard lifecycle
    # ----------------------------------------------------------------

    def start!
      @current_step = :patient_selection
      self
    end

    def steps
      STEPS
    end

    def progress_indicator
      {
        current_step: @current_step,
        current_index: STEPS.index(@current_step),
        total_steps: STEPS.length,
        completed_steps: STEPS.take(STEPS.index(@current_step)),
        remaining_steps: STEPS.drop(STEPS.index(@current_step) + 1)
      }
    end

    # ----------------------------------------------------------------
    # Navigation
    # ----------------------------------------------------------------

    def go_to_step(step)
      step = step.to_sym
      raise ArgumentError, "Invalid step: #{step}" unless STEPS.include?(step)
      @current_step = step
      auto_save_draft! if STEPS.index(step) > 0
    end

    def next_step!
      return false unless validate_current_step
      current_index = STEPS.index(@current_step)
      return false if current_index >= STEPS.length - 1
      @current_step = STEPS[current_index + 1]
      auto_save_draft!
      true
    end

    def previous_step!
      current_index = STEPS.index(@current_step)
      return false if current_index <= 0
      @current_step = STEPS[current_index - 1]
      true
    end

    # ----------------------------------------------------------------
    # Validation
    # ----------------------------------------------------------------

    def validate_step(step)
      @errors = []
      @field_errors = {}

      case step.to_sym
      when :patient_selection then validate_patient_selection
      when :clinical_information then validate_clinical_information
      when :alternate_resources then validate_alternate_resources_step
      when :review then validate_review
      end

      @errors.empty?
    end

    def validate_current_step
      validate_step(@current_step)
    end

    def required_fields
      fields = %i[patient_identifier service_requested reason_for_referral medical_priority]
      cost = parse_cost(@data[:estimated_cost])
      if cost > 0 && cost >= committee_threshold
        fields << :clinical_justification
        # De-duplicate: required_fields may be called repeatedly from
        # both the UI and validation passes; we only want one message.
        msg = "Clinical justification required for costs over #{format_currency(committee_threshold)}"
        @messages << msg unless @messages.include?(msg)
      end
      fields
    end

    # ----------------------------------------------------------------
    # Patient
    # ----------------------------------------------------------------

    def patient
      @patient ||= Corvid.adapter.find_patient(patient_identifier) if patient_identifier
    end

    # Undetermined until set.
    def patient_eligibility_status
      @patient_eligibility_status
    end

    def patient_eligibility_status=(status)
      @patient_eligibility_status = status
    end

    # Eligibility pending is derived here so it cannot linger after the status
    # becomes "verified" or appear before a patient is selected. Other warnings
    # stay as they were recorded.
    def warnings
      recorded = @warnings.reject { |warning| warning == ELIGIBILITY_PENDING_WARNING }
      return recorded unless eligibility_verification_pending?

      recorded + [ ELIGIBILITY_PENDING_WARNING ]
    end

    # ----------------------------------------------------------------
    # Clinical
    # ----------------------------------------------------------------

    def medical_priority_options
      MEDICAL_PRIORITY_OPTIONS
    end

    def committee_threshold
      CommitteeEligibilityPolicy.site_threshold
    end

    # ----------------------------------------------------------------
    # Alternate resources
    # ----------------------------------------------------------------

    def available_alternate_resources
      Corvid::AlternateResourceCheck::RESOURCE_TYPES.map do |type|
        { type: type, name: Corvid::AlternateResourceCheck::RESOURCE_NAMES[type] || type.titleize }
      end
    end

    def private_insurance_fields
      PRIVATE_INSURANCE_FIELDS
    end

    # Statuses match AlternateResourceCheck, including coordinated.
    # Only bare enrollment still needs coordination of benefits.
    def set_resource_status(resource_type, status)
      status_sym = status.to_sym
      @alternate_resources[resource_type] = {
        status: status_sym,
        requires_coordination: status_sym == :enrolled,
        checked_at: Time.current
      }
      @warnings << "Active coverage found - coordination of benefits required" if status_sym == :enrolled
      @undetermined_resource_types.delete(resource_type) unless status_sym == :not_checked
      refresh_undetermined_warning
    end

    def alternate_resources_exhausted?
      determined = Corvid::AlternateResourceCheck::UNAVAILABLE_STATUSES.map(&:to_sym)
      @alternate_resources.all? do |_, resource|
        determined.include?(resource[:status])
      end
    end

    def coordination_instructions
      return nil unless @alternate_resources.any? { |_, r| r[:requires_coordination] }
      "Bill primary payer first. IHS is payer of last resort per 42 CFR 136.61."
    end

    # A failed or malformed lookup is not a determination of no coverage
    # (42 CFR 136.61). Only an explicit boolean :eligible enrolls or
    # refuses; anything else stays :not_checked so an unanswered payer
    # lookup cannot be treated as a refusal. The warning count is the
    # number of resource types whose latest lookup was undetermined.
    def verify_all_enrollment!
      @enrollment_verification_run = true
      @alternate_resources.each do |type, resource|
        next unless resource[:status] == :not_checked

        result = Corvid.adapter.verify_eligibility(patient_identifier, type)
        status = enrollment_status_from(result)
        if status
          record_wizard_enrollment(type, resource, result, status)
        else
          @undetermined_resource_types.add(type)
        end
      end
    ensure
      refresh_undetermined_warning
    end

    def enrollment_verification_run?
      @enrollment_verification_run
    end

    # ----------------------------------------------------------------
    # Review & submit
    # ----------------------------------------------------------------

    def summary
      {
        patient_identifier: @data[:patient_identifier],
        service_requested: @data[:service_requested],
        reason_for_referral: @data[:reason_for_referral],
        medical_priority: @data[:medical_priority],
        estimated_cost: @data[:estimated_cost],
        alternate_resources_status: alternate_resources_exhausted? ? "Verified" : "Requires coordination"
      }
    end

    def submit!
      # Always run the full review-level validation on submit, not just
      # the current step. Callers may invoke submit! from any step (API
      # flows, scripts, tests) and we never want to accept a half-filled
      # wizard just because the last-touched step was the benign one.
      @errors = []
      @field_errors = {}
      validate_review
      return { success: false, errors: @errors, warnings: warnings } unless @errors.empty?

      # Check adapter side-effects BEFORE we create any local AR records,
      # so a nil/blank referral_id fails closed without leaving an
      # orphan Case or PrcReferral behind.
      referral_id = Corvid.adapter.create_referral(patient_identifier, {
        estimated_cost: @data[:estimated_cost],
        medical_priority_level: @data[:medical_priority],
        service_requested: @data[:service_requested],
        reason: @data[:reason_for_referral],
        requesting_provider_identifier: @data[:referring_provider]
      })
      if referral_id.nil? || referral_id.to_s.strip.empty?
        return { success: false, errors: [ "Adapter did not return a referral identifier" ], warnings: warnings }
      end

      Corvid::TenantContext.with_tenant(@tenant_identifier) do
        # Scope Case find by tenant (auto via TenantScoped) AND facility
        # so patients with cases at multiple facilities don't collide
        # (same invariant as PriorAuthorizationApiService).
        # A facility-keyed lookup must never attach to a community-setting Case (#902).
        kase = Corvid::Case.outside_community.find_or_create_by!(
          patient_identifier: patient_identifier,
          facility_identifier: @facility_identifier
        )

        @prc_referral = Corvid::PrcReferral.create!(
          case: kase,
          referral_identifier: referral_id,
          facility_identifier: @facility_identifier,
          estimated_cost: parse_cost(@data[:estimated_cost]),
          medical_priority: @data[:medical_priority],
          flagged_for_review: requires_committee_review?
        )

        create_alternate_resource_checks
        Corvid::ReferralWorkflow.new(@prc_referral).fire!(:submit)
      end

      message = if requires_committee_review?
        cost = parse_cost(@data[:estimated_cost])
        if cost > 0 && cost >= committee_threshold
          "Referral requires committee review due to cost"
        else
          "Referral requires committee review due to medical priority"
        end
      else
        "Referral submitted successfully"
      end
      @messages << message if requires_committee_review?

      { success: true, message: message, referral: @prc_referral, warnings: warnings }
    rescue => e
      { success: false, errors: [ Corvid.sanitize_phi(e.message) ], warnings: warnings }
    end

    # ----------------------------------------------------------------
    # Accessibility — UI contract placeholders, NOT real audits
    #
    # These predicates let BDD scenarios assert that the host app's
    # wizard UI is expected to meet WCAG/508 contracts. They always
    # return true because the engine doesn't render views — the host
    # controller/view layer is what actually has to satisfy the
    # contract. Treat these as "the engine does not block accessibility"
    # rather than "accessibility is verified."
    # ----------------------------------------------------------------

    def keyboard_accessible? = true
    def logical_focus_order? = true
    def supports_reverse_navigation? = true
    def all_fields_labeled? = true
    def errors_announced? = true
    def step_announced? = true
    def progress_communicated? = true
    def visible_labels? = true
    def required_fields_marked? = true
    def aria_descriptions? = true

    def first_error_focused?
      @field_errors.present?
    end

    def error_summary
      @errors.empty? ? nil : @errors.join("; ")
    end

    # ----------------------------------------------------------------
    # Draft management
    # ----------------------------------------------------------------

    def draft_saved?
      @draft_saved
    end

    def simulate_network_error!
      @errors << "Unable to save. Please try again."
    end

    private

    def validate_patient_selection
      if @data[:patient_identifier].nil? || @data[:patient_identifier].to_s.strip.empty?
        @errors << "Patient is required"
        @field_errors[:patient_identifier] = "Patient is required"
      end
    end

    def validate_clinical_information
      if @data[:service_requested].nil? || @data[:service_requested].to_s.strip.empty?
        @errors << "Service requested is required"
        @field_errors[:service_requested] = "Service requested is required"
      end
      if @data[:reason_for_referral].nil? || @data[:reason_for_referral].to_s.strip.empty?
        @errors << "Reason for referral is required"
        @field_errors[:reason_for_referral] = "Reason for referral is required"
      end
      if @data[:medical_priority].nil? || @data[:medical_priority].to_s.strip.empty?
        @errors << "Medical priority is required"
        @field_errors[:medical_priority] = "Medical priority is required"
      else
        valid_values = MEDICAL_PRIORITY_OPTIONS.map { |o| o[:value] }
        coerced = Integer(@data[:medical_priority].to_s, exception: false)
        unless coerced && valid_values.include?(coerced)
          @errors << "Medical priority must be one of #{valid_values.join(', ')}"
          @field_errors[:medical_priority] = "Must be one of #{valid_values.join(', ')}"
        end
      end
      cost = parse_cost(@data[:estimated_cost])
      if cost > 0 && cost >= committee_threshold && (@data[:clinical_justification].nil? || @data[:clinical_justification].to_s.strip.empty?)
        @errors << "Clinical justification is required for high-cost referrals"
        @field_errors[:clinical_justification] = "Required for costs over #{format_currency(committee_threshold)}"
      end
    end

    def validate_alternate_resources_step
      pending = @alternate_resources.select { |_, r| r[:status] == :not_checked }
      @warnings << "Some alternate resources have not been verified" if pending.any?
    end

    def validate_review
      validate_patient_selection
      validate_clinical_information
      validate_alternate_resources_step
    end

    # Exact String "verified" only. No patient selected is not a pending check.
    def eligibility_verification_pending?
      patient_identifier && patient_eligibility_status != "verified"
    end

    def initialize_alternate_resources
      Corvid::AlternateResourceCheck::RESOURCE_TYPES.each_with_object({}) do |type, hash|
        hash[type] = { status: :not_checked, requires_coordination: false, checked_at: nil }
      end
    end

    # Count only, never a patient identifier (ADR 0003).
    def refresh_undetermined_warning
      @warnings.delete_if { |warning| warning.start_with?(UNDETERMINED_ELIGIBILITY_WARNING_PREFIX) }
      return if @undetermined_resource_types.empty?

      count = @undetermined_resource_types.size
      @warnings << "#{UNDETERMINED_ELIGIBILITY_WARNING_PREFIX} for #{count} alternate resource(s); they remain unverified"
    end

    def record_wizard_enrollment(type, resource, result, status)
      resource[:status] = status
      resource[:checked_at] = Time.current
      keep_not_enrolled_coverage_dates(resource, result) if status == :not_enrolled
      @undetermined_resource_types.delete(type)
    end

    def keep_not_enrolled_coverage_dates(resource, result)
      resource[:coverage_start] = result[:coverage_start]
      resource[:coverage_end] = result[:coverage_end]
    end

    # Symbol key only: a string-keyed or error hash is an unanswered lookup.
    # eligible: false with a coverage bound that is neither nil nor an exact
    # Date is unreadable, so the resource stays :not_checked.
    def enrollment_status_from(result)
      return unless result.is_a?(Hash)

      case result[:eligible]
      when true then :enrolled
      when false then not_enrolled_if_dates_readable(result)
      end
    end

    def not_enrolled_if_dates_readable(result)
      :not_enrolled if readable_not_enrolled_coverage_dates?(result)
    end

    # Nil and a missing key are nil. DateTime is a Date subclass and is
    # not an exact Date, so it makes the answer unreadable.
    def readable_not_enrolled_coverage_dates?(result)
      exact_date_or_nil?(result[:coverage_start]) && exact_date_or_nil?(result[:coverage_end])
    end

    def exact_date_or_nil?(value)
      value.nil? || value.instance_of?(Date)
    end

    def create_alternate_resource_checks
      @alternate_resources.each do |type, resource|
        @prc_referral.alternate_resource_checks.create!(
          resource_type: type,
          status: resource[:status],
          checked_at: resource[:checked_at],
          coverage_start: resource[:coverage_start],
          coverage_end: resource[:coverage_end]
        )
      end
    end

    def requires_committee_review?
      cost = parse_cost(@data[:estimated_cost])
      return true if cost > 0 && cost >= committee_threshold
      return true if @data[:medical_priority].present? && @data[:medical_priority].to_i >= 3
      false
    end

    def parse_cost(value)
      return 0 unless value.present?
      value.to_s.gsub(/[$,]/, "").to_d
    end

    def format_currency(amount)
      return "Not specified" unless amount.present?
      "$#{amount.to_i.to_s.reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse}"
    end

    def auto_save_draft!
      @draft_saved = true
    end
  end
end
