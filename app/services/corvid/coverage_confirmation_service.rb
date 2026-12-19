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
  # tenant explicitly, and the facility when the service has one: the
  # referral, service line and Case lookups all name it, so another
  # facility's Case never establishes coverage. The facility narrows, never
  # resolves: ambiguity (two referrals in the tenant sharing an
  # authorization number, two patients sharing a name and date of birth) is
  # judged tenant-wide before the facility applies, and stays
  # :ambiguous_match even when the facility would leave one candidate. On
  # the patient path the matched patient's referrals are also judged
  # tenant-wide first: when that answers :ambiguous_match or
  # :contradictory, the facility-scoped confirmation answers the same and
  # never :covered, :pending or :not_covered.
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
    # Only a referral on an open Case counts; a closed or inactive Case's
    # referrals are ignored like draft or cancelled ones.
    CURRENT_CASE_STATUS = "active"

    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/
    # Caller identifiers are opaque tokens, never free text: they are stored
    # in the append-only audit row, so a name typed in their place must be
    # refused, not recorded. Same shape as the audit table's constraint.
    IDENTIFIER_FORMAT = CoverageConfirmation::IDENTIFIER_FORMAT
    # Longest authorization number looked up. Anything longer is not one.
    MAX_AUTHORIZATION_NUMBER_LENGTH = 64
    # Bounds on a patient name, after squish. The adapter is searched once
    # per word, so an unbounded name is an unbounded number of searches; a
    # longer name, or one with more words (split on whitespace and commas),
    # is not a usable request and answers incomplete_request unsearched.
    MAX_PATIENT_NAME_WORDS = 8
    MAX_PATIENT_NAME_LENGTH = 200
    # What separates the words searched for: whitespace, and commas, which
    # FHIR name search reads as OR and a display name like "Quill, Testy"
    # carries. A word sent to the adapter never contains either.
    NAME_WORD_SEPARATOR = /[\s,]+/

    # The normalized request. Values here never reach a log or the audit row
    # except service_code, service_date and lookup_method.
    Request = Struct.new(
      :lookup_method, :authorization_number, :patient_name, :date_of_birth,
      :service_code, :service_date, :complete, keyword_init: true
    )

    # What the determination found, before it becomes a result and an audit.
    Outcome = Struct.new(:answer, :reason, :authorization_number, :prc_referral_id, keyword_init: true)

    # Tenant-wide reasons a facility never resolves (see determine_by_patient).
    UNRESOLVABLE_REASONS = %i[ambiguous_match contradictory].freeze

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

    # The message names the argument only, never its value. Blank, text
    # that is not valid UTF-8, and anything not identifier-shaped (a name,
    # say) raise before the adapter is called or an audit row is written.
    def required_identifier!(value, name)
      text = utf8_text(value)
      stripped = text&.strip
      raise ArgumentError, "#{name} is required" if stripped.nil? || stripped.empty?
      raise ArgumentError, "#{name} must be an identifier" unless IDENTIFIER_FORMAT.match?(stripped)

      stripped
    end

    # The value as valid UTF-8 text without NUL, or nil when it is not a
    # String or cannot be. Converts from another encoding when it can.
    def utf8_text(value)
      return nil unless value.is_a?(String)

      text = value.encode(Encoding::UTF_8)
      text.valid_encoding? && !text.include?("\0") ? text : nil
    rescue EncodingError
      nil
    end

    def build_request(authorization_number:, patient_name:, date_of_birth:, service_code:, service_date:)
      auth = given_text(authorization_number) { |text| authorization_text(text) }
      name = given_text(patient_name) { |text| patient_name_text(text) }
      dob_given = !date_of_birth.nil?
      lookup_method = lookup_method_for(auth, name, dob_given)
      code = service_code_text(service_code)
      date = date_only(service_date)
      dob = date_only(date_of_birth)

      Request.new(
        lookup_method: lookup_method, authorization_number: auth, patient_name: name,
        date_of_birth: dob, service_code: code, service_date: date,
        complete: request_complete?(lookup_method, auth, name, dob, code, date)
      )
    end

    # nil when not given; :invalid when given but not usable text (not a
    # String, not valid UTF-8, or containing NUL). Blank after the block is
    # nil; the block returns :invalid for text it refuses.
    def given_text(value)
      return nil if value.nil?

      text = utf8_text(value)
      return :invalid if text.nil?

      yield(text).presence
    end

    # Squished, or :invalid when longer than MAX_PATIENT_NAME_LENGTH, with
    # more than MAX_PATIENT_NAME_WORDS words, or with no word at all (only
    # commas). Blank stays blank (not given).
    def patient_name_text(text)
      squished = text.squish
      return squished if squished.empty?
      return :invalid if squished.length > MAX_PATIENT_NAME_LENGTH

      word_count = name_words(squished).size
      return :invalid if word_count.zero? || word_count > MAX_PATIENT_NAME_WORDS

      squished
    end

    # The words of a name: split on whitespace and commas, empty pieces
    # dropped. Never contains a comma or whitespace.
    def name_words(name)
      name.split(NAME_WORD_SEPARATOR).reject(&:empty?)
    end

    def authorization_text(text)
      stripped = text.strip
      stripped.length > MAX_AUTHORIZATION_NUMBER_LENGTH ? :invalid : stripped
    end

    # Stripped and upper-cased, or nil when blank or not code-shaped. Only a
    # code-shaped value is ever looked up or written to the audit row.
    def service_code_text(value)
      code = utf8_text(value)&.strip&.upcase
      PrcReferralServiceLine.service_code?(code) ? code : nil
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

    # A Date only, within PrcReferralServiceLine::USABLE_DATES. A DateTime,
    # Time, String, a Date outside that range, or anything else is not a
    # date here, so it never reaches a query or the audit row.
    def date_only(value)
      PrcReferralServiceLine.usable_date?(value) ? value : nil
    end

    # -- determination -----------------------------------------------------------

    def determine(request)
      return could_not_determine(:incomplete_request) unless request.complete
      return determine_by_patient(request) unless request.lookup_method == "authorization_number"

      candidates = referrals_by_authorization(request)
      return candidates if candidates.is_a?(Outcome)

      matched = matching_referrals(candidates, request, facility)
      combine(matched, current_case_ids(matched, case_scope))
    end

    # Candidates are found tenant-wide (no facility predicate) and the
    # ambiguity check runs on that set: more than one referral in the tenant
    # with the number is :ambiguous_match whatever the service's facility.
    # Only then does the facility apply: the single candidate's referral and
    # its Case must both carry it, otherwise :no_record. The facility
    # narrows, never resolves an ambiguous lookup.
    def referrals_by_authorization(request)
      candidates = tenant_referral_scope
        .where(authorization_number: request.authorization_number)
        .where(case_id: tenant_case_scope.select(:id))
        .to_a
      return could_not_determine(:no_record) if candidates.empty?
      return could_not_determine(:ambiguous_match) if candidates.size > 1

      candidates = referral_scope.where(id: candidates.first.id, case_id: case_scope.select(:id)).to_a
      return could_not_determine(:no_record) if candidates.empty?

      candidates
    end

    # The patient is matched once (an ambiguous patient match is judged
    # before any facility applies). With a facility, the one patient's
    # referrals are first judged tenant-wide (referrals, service lines and
    # Cases in the tenant, no facility predicate): when that answers
    # :ambiguous_match or :contradictory, so does the facility-scoped
    # confirmation. The facility narrows, never resolves. Any other
    # tenant-wide answer is set aside and the facility-scoped determination
    # decides, so a facility with no matching referral still answers
    # :no_record or :no_matching_service, never :covered.
    def determine_by_patient(request)
      identifiers = matching_patient_identifiers(request)
      return identifiers if identifiers.is_a?(Outcome)
      return could_not_determine(:no_record) if identifiers.empty?
      return could_not_determine(:ambiguous_match) if identifiers.size > 1

      identifier = identifiers.first
      if facility
        tenant_wide = patient_outcome(identifier, request, tenant_referral_scope, tenant_case_scope, nil)
        return tenant_wide if unresolvable?(tenant_wide)
      end

      patient_outcome(identifier, request, referral_scope, case_scope, facility)
    end

    # The outcome for one patient's referrals within the given referral and
    # Case scopes, with service lines filtered by `line_facility` when set.
    def patient_outcome(identifier, request, referrals, cases, line_facility)
      candidates = referrals
        .where(case_id: cases.where(patient_identifier: identifier).select(:id))
        .to_a
      return could_not_determine(:no_record) if candidates.empty?

      matched = matching_referrals(candidates, request, line_facility)
      combine(matched, current_case_ids(matched, cases))
    end

    def unresolvable?(outcome)
      outcome.answer == :could_not_determine && UNRESOLVABLE_REASONS.include?(outcome.reason)
    end

    # Distinct identifiers of patients whose display name equals the input
    # (after squish and downcase) and whose date of birth equals the input.
    # A substring hit is not a match. Any adapter failure (including an
    # unsupported operation), or a matched patient without an identifier,
    # is a failed lookup.
    #
    # The adapter is searched once per word of the name (at most
    # MAX_PATIENT_NAME_WORDS, split on whitespace and commas, distinct
    # ignoring case) and the results are combined, so a patient stored with
    # other spacing or case ("Testy Quill" stored with two spaces, a tab, or
    # in upper case) is still a candidate and makes the match ambiguous
    # rather than unseen. The match itself compares the whole name, commas
    # included, after squish and downcase.
    def matching_patient_identifiers(request)
      patients = patient_candidates(request.patient_name)
      return could_not_determine(:lookup_failed) if patients.nil?

      wanted_name = request.patient_name.downcase
      matched = patients.select do |patient|
        patient_attribute(patient, :display_name).to_s.squish.downcase == wanted_name &&
          adapter_date(patient_attribute(patient, :dob)) == request.date_of_birth
      end
      identifiers = matched.map { |patient| patient_attribute(patient, :identifier).to_s.strip }
      return could_not_determine(:lookup_failed) if identifiers.any?(&:empty?)

      identifiers.uniq
    # NotImplementedError is a ScriptError, not a StandardError: an adapter
    # without patient search (Ports::Ehr's default raises
    # UnsupportedOperation) is a failed lookup too.
    rescue NotImplementedError, StandardError
      could_not_determine(:lookup_failed)
    end

    # Every patient any word of the name finds, or nil when any search does
    # not answer with an Array. Exceptions propagate to the caller, which
    # treats them as a failed lookup. No word searched contains a comma.
    def patient_candidates(name)
      name_words(name).uniq(&:downcase).each_with_object([]) do |word, candidates|
        found = @adapter.search_patients(word)
        return nil unless found.is_a?(Array)

        candidates.concat(found)
      end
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

    # Candidates with a service line in this tenant (and `line_facility`,
    # when given) whose code equals the input and whose inclusive span
    # covers the service date.
    def matching_referrals(candidates, request, line_facility)
      lines = PrcReferralServiceLine.unscoped
        .where(tenant_identifier: tenant, prc_referral_id: candidates.map(&:id))
        .where("upper(btrim(service_code)) = ?", request.service_code)
        .where(service_from: ..request.service_date, service_through: request.service_date..)
      lines = lines.where(facility_identifier: line_facility) if line_facility
      matched_ids = lines.distinct.pluck(:prc_referral_id)

      candidates.select { |referral| matched_ids.include?(referral.id) }
    end

    # Ids of the matched referrals' Cases that are open (status "active")
    # within `cases` (a tenant scope, narrowed to the facility or not). A
    # referral on a closed or inactive Case is not a current authorization,
    # review or refusal.
    def current_case_ids(matched, cases)
      return [] if matched.empty?

      cases.where(id: matched.map(&:case_id), status: CURRENT_CASE_STATUS).pluck(:id)
    end

    # -- combination -------------------------------------------------------------

    # A referral whose Case is not current counts as ignored, like draft or
    # cancelled; if nothing else matched, the answer is :not_in_review.
    def combine(matched, current_case_ids)
      return could_not_determine(:no_matching_service) if matched.empty?

      current = matched.select { |r| current_case_ids.include?(r.case_id) }
      approved = current.select { |r| APPROVED_STATUSES.include?(r.status) }
      in_review = current.select { |r| IN_REVIEW_STATUSES.include?(r.status) }
      refused = current.select { |r| REFUSED_STATUSES.include?(r.status) }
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

    # Tenant only, no facility predicate: used to judge ambiguity.
    def tenant_referral_scope
      PrcReferral.unscoped.where(tenant_identifier: tenant)
    end

    def tenant_case_scope
      Case.unscoped.where(tenant_identifier: tenant)
    end

    # Tenant, and the facility when the service has one.
    def referral_scope
      facility ? tenant_referral_scope.where(facility_identifier: facility) : tenant_referral_scope
    end

    def case_scope
      facility ? tenant_case_scope.where(facility_identifier: facility) : tenant_case_scope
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
