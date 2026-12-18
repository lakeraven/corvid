# frozen_string_literal: true

module Corvid
  # Answers an outside facility's question "is this planned service covered
  # by PRC?" (corvid#963) with a minimum-necessary
  # CoverageConfirmationResult: :covered (with the authorization number),
  # :pending, :not_covered, or :could_not_determine, plus a reason code.
  #
  # Absence of data is never verification. A missing or unknown record, a
  # failed lookup, an ambiguous match or contradictory referrals answer
  # :could_not_determine and say why; only a denial or deferral on a
  # matching referral answers :not_covered (determined no). Pending means
  # hold, not self-pay.
  #
  # `tenant:` is required and never filled from TenantContext; an ambient
  # tenant that differs raises CrossTenantAccessError. Every query names the
  # tenant explicitly, and the facility when the service has one.
  #
  # Every call that passes the caller check writes exactly one
  # CoverageConfirmation audit row with `create!`; if it cannot be written,
  # `confirm` raises and returns no answer. The patient name, date of birth
  # and authorization number are never stored in the audit row and never
  # logged by this service.
  class CoverageConfirmationService
    include ExplicitTenantScope

    APPROVED_STATUSES = %w[authorized].freeze
    IN_REVIEW_STATUSES = %w[
      submitted eligibility_review management_approval alternate_resource_review
      priority_assignment committee_review exception_review
    ].freeze
    REFUSED_STATUSES = %w[denied deferred].freeze
    IGNORED_STATUSES = %w[draft cancelled].freeze

    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/

    # The normalized request. Values here never reach a log or the audit row
    # except service_code, service_date and lookup_method.
    Request = Struct.new(
      :lookup_method, :authorization_number, :patient_name, :date_of_birth,
      :service_code, :service_date, :complete, keyword_init: true
    )

    # What the determination found, before it becomes a result and an audit.
    Outcome = Struct.new(:answer, :reason, :authorization_number, :prc_referral_id, keyword_init: true)

    attr_reader :tenant, :facility

    def initialize(tenant:, adapter:, facility: nil)
      assign_explicit_scope!(tenant: tenant, facility: facility)
      @adapter = adapter
    end

    def confirm(requested_by:, requesting_organization:, service_code:, service_date:,
                authorization_number: nil, patient_name: nil, date_of_birth: nil)
      requester = required_identifier!(requested_by, "requested_by")
      organization = required_identifier!(requesting_organization, "requesting_organization")
      guard_ambient_tenant!

      request = build_request(
        authorization_number: authorization_number, patient_name: patient_name,
        date_of_birth: date_of_birth, service_code: service_code, service_date: service_date
      )

      with_service_tenant do
        outcome = determine(request)
        record!(request, outcome, requester, organization)
        CoverageConfirmationResult.new(
          answer: outcome.answer, reason: outcome.reason,
          authorization_number: outcome.authorization_number
        )
      end
    end

    private

    # -- request ---------------------------------------------------------------

    # The message names the argument only, never its value.
    def required_identifier!(value, name)
      stripped = value.is_a?(String) ? value.strip : nil
      raise ArgumentError, "#{name} is required" if stripped.nil? || stripped.empty?

      stripped
    end

    def build_request(authorization_number:, patient_name:, date_of_birth:, service_code:, service_date:)
      auth = given_text(authorization_number) { |text| text.strip }
      name = given_text(patient_name) { |text| text.squish }
      dob_given = !date_of_birth.nil?
      lookup_method = lookup_method_for(auth, name, dob_given)
      code = service_code.is_a?(String) ? service_code.strip.upcase.presence : nil
      date = date_only(service_date)
      dob = date_only(date_of_birth)

      Request.new(
        lookup_method: lookup_method, authorization_number: auth, patient_name: name,
        date_of_birth: dob, service_code: code, service_date: date,
        complete: request_complete?(lookup_method, auth, name, dob, code, date)
      )
    end

    # nil when not given; :invalid when given but not usable text.
    def given_text(value)
      return nil if value.nil?
      return :invalid unless value.is_a?(String)

      yield(value).presence
    end

    # Exactly one path. Neither, both, or a partial patient path is unspecified.
    def lookup_method_for(auth, name, dob_given)
      auth_given = !auth.nil?
      patient_given = !name.nil? || dob_given
      return "unspecified" if auth_given == patient_given
      return "authorization_number" if auth_given
      return "patient_and_date_of_birth" if !name.nil? && dob_given

      "unspecified"
    end

    def request_complete?(lookup_method, auth, name, dob, code, date)
      return false if code.nil? || date.nil?

      case lookup_method
      when "authorization_number" then auth.is_a?(String)
      when "patient_and_date_of_birth" then name.is_a?(String) && !dob.nil?
      else false
      end
    end

    # A Date only. A DateTime, Time, String or anything else is not a date here.
    def date_only(value)
      value.instance_of?(::Date) ? value : nil
    end

    # -- determination -----------------------------------------------------------

    def determine(request)
      return could_not_determine(:incomplete_request) unless request.complete

      candidates = request.lookup_method == "authorization_number" ? referrals_by_authorization(request) : referrals_by_patient(request)
      return candidates if candidates.is_a?(Outcome)

      combine(matching_referrals(candidates, request))
    end

    def referrals_by_authorization(request)
      candidates = referral_scope
        .where(authorization_number: request.authorization_number)
        .where(case_id: case_scope.select(:id))
        .to_a
      return could_not_determine(:no_record) if candidates.empty?
      return could_not_determine(:ambiguous_match) if candidates.size > 1

      candidates
    end

    def referrals_by_patient(request)
      identifiers = matching_patient_identifiers(request)
      return identifiers if identifiers.is_a?(Outcome)
      return could_not_determine(:no_record) if identifiers.empty?
      return could_not_determine(:ambiguous_match) if identifiers.size > 1

      candidates = referral_scope
        .where(case_id: case_scope.where(patient_identifier: identifiers.first).select(:id))
        .to_a
      return could_not_determine(:no_record) if candidates.empty?

      candidates
    end

    # Distinct identifiers of patients whose display name equals the input
    # (after squish and downcase) and whose date of birth equals the input.
    # A substring hit is not a match. Any adapter failure, or a matched
    # patient without an identifier, is a failed lookup.
    def matching_patient_identifiers(request)
      patients = @adapter.search_patients(request.patient_name)
      return could_not_determine(:lookup_failed) unless patients.is_a?(Array)

      wanted_name = request.patient_name.downcase
      matched = patients.select do |patient|
        patient_attribute(patient, :display_name).to_s.squish.downcase == wanted_name &&
          adapter_date(patient_attribute(patient, :dob)) == request.date_of_birth
      end
      identifiers = matched.map { |patient| patient_attribute(patient, :identifier).to_s.strip }
      return could_not_determine(:lookup_failed) if identifiers.any?(&:empty?)

      identifiers.uniq
    rescue StandardError
      could_not_determine(:lookup_failed)
    end

    def patient_attribute(patient, name)
      return patient[name] || patient[name.to_s] if patient.is_a?(Hash)

      patient.respond_to?(name) ? patient.public_send(name) : nil
    end

    # Adapter dates may be a Date or an ISO YYYY-MM-DD string. Anything else,
    # or an impossible day, is nil and never matches.
    def adapter_date(value)
      return value if value.instance_of?(::Date)
      return nil unless value.is_a?(String) && value.match?(ISO_DATE)

      ::Date.strptime(value, "%Y-%m-%d")
    rescue ::Date::Error
      nil
    end

    # Candidates with a service line in this tenant (and facility) whose code
    # equals the input and whose inclusive span covers the service date.
    def matching_referrals(candidates, request)
      lines = PrcReferralServiceLine.unscoped
        .where(tenant_identifier: tenant, prc_referral_id: candidates.map(&:id))
        .where("upper(btrim(service_code)) = ?", request.service_code)
        .where(service_from: ..request.service_date, service_through: request.service_date..)
      lines = lines.where(facility_identifier: facility) if facility
      matched_ids = lines.distinct.pluck(:prc_referral_id)

      candidates.select { |referral| matched_ids.include?(referral.id) }
    end

    # -- combination -------------------------------------------------------------

    def combine(matched)
      return could_not_determine(:no_matching_service) if matched.empty?

      approved = matched.select { |r| APPROVED_STATUSES.include?(r.status) }
      in_review = matched.select { |r| IN_REVIEW_STATUSES.include?(r.status) }
      refused = matched.select { |r| REFUSED_STATUSES.include?(r.status) }
      known = APPROVED_STATUSES + IN_REVIEW_STATUSES + REFUSED_STATUSES + IGNORED_STATUSES
      # Unreachable while the status check constraint holds; fail closed if not.
      return could_not_determine(:not_in_review) if matched.any? { |r| !known.include?(r.status) }

      return could_not_determine(:contradictory) if approved.any? && refused.any?
      return covered(approved) if approved.any?
      return determined(:pending, :in_review, in_review) if in_review.any?
      return refused_outcome(refused) if refused.any?

      could_not_determine(:not_in_review)
    end

    def covered(approved)
      numbers = approved.map { |r| r.authorization_number.to_s.strip }
      return could_not_determine(:incomplete_authorization) if numbers.any?(&:empty?)
      return could_not_determine(:ambiguous_match) if numbers.uniq.size > 1

      Outcome.new(
        answer: :covered, reason: :authorized, authorization_number: numbers.first,
        prc_referral_id: single_referral_id(approved)
      )
    end

    def refused_outcome(refused)
      reason = refused.any? { |r| r.status == "denied" } ? :denied : :deferred
      determined(:not_covered, reason, refused)
    end

    def determined(answer, reason, referrals)
      Outcome.new(answer: answer, reason: reason, authorization_number: nil,
        prc_referral_id: single_referral_id(referrals))
    end

    def could_not_determine(reason)
      Outcome.new(answer: :could_not_determine, reason: reason, authorization_number: nil, prc_referral_id: nil)
    end

    def single_referral_id(referrals)
      referrals.size == 1 ? referrals.first.id : nil
    end

    # -- scopes ------------------------------------------------------------------

    def referral_scope
      scope = PrcReferral.unscoped.where(tenant_identifier: tenant)
      facility ? scope.where(facility_identifier: facility) : scope
    end

    def case_scope
      Case.unscoped.where(tenant_identifier: tenant)
    end

    # -- audit -------------------------------------------------------------------

    def record!(request, outcome, requester, organization)
      CoverageConfirmation.create!(
        tenant_identifier: tenant,
        facility_identifier: facility,
        requested_by_identifier: requester,
        requesting_organization_identifier: organization,
        lookup_method: request.lookup_method,
        service_code: request.service_code,
        service_date: request.service_date,
        answer: outcome.answer.to_s,
        reason: outcome.reason.to_s,
        prc_referral_id: outcome.prc_referral_id
      )
    end
  end
end
