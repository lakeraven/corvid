# frozen_string_literal: true

module Corvid
  # PRC authorization and denial letters, rendered from PolicyTemplates as
  # HTML (#929). Letters carry PHI, so this fails closed, in order:
  # arguments (type, recipient, format; PDF is refused), explicit tenant
  # (never filled from TenantContext), a nil referral, then the referral
  # scope guard (tenant, facility, persisted row, ambient tenant). Every
  # database read runs inside `with_service_tenant` with an explicit tenant
  # filter. Status and authorization number come from the persisted row.
  #
  # A letter is generated only when the record shows the decision. Status
  # that disagrees with the letter type is DeterminedNoError. Anything
  # missing, unreadable, blank, or contradictory (no finalized review for a
  # denial, a later review that disagrees, a vault miss, an adapter error,
  # an unfilled citation block) is CouldNotDetermineError. Nothing is
  # defaulted: an appeal deadline is never computed here.
  #
  # Every adapter call uses the injected adapter (default Corvid.adapter).
  # Adapter errors are not chained, since their messages may hold PHI.
  # Error messages name the missing item only, never a value.
  class LetterGenerator
    include ExplicitTenantScope

    class Error < StandardError
      def outcome = nil
    end

    class CouldNotDetermineError < Error
      def outcome = :could_not_determine
    end

    class DeterminedNoError < Error
      def outcome = :determined_no
    end

    class UnsupportedFormatError < ArgumentError; end

    TYPES = %i[authorization denial].freeze
    RECIPIENTS = %i[provider member].freeze
    FORMATS = %i[html].freeze
    REQUIRED_STATUS = { authorization: "authorized", denial: "denied" }.freeze
    TITLES = { authorization: "Authorization letter", denial: "Denial letter" }.freeze
    RENDERED_AT_CLASSES = [ Time, DateTime, ActiveSupport::TimeWithZone ].freeze
    NONE_RECORDED = "None recorded"
    # Any run of whitespace or line breaks becomes one space; the renderer
    # refuses a multi-line field.
    LINE_BREAKS = /(?:\R|\s)+/

    attr_reader :tenant, :facility

    def self.generate(type:, referral:, recipient:, format:, tenant:, facility: nil, adapter: nil,
                      rendered_at: Time.current, library: PolicyTemplates::Library.default)
      validate_arguments!(type, recipient, format, rendered_at)
      new(tenant: tenant, facility: facility, adapter: adapter, library: library)
        .generate(type: type, referral: referral, recipient: recipient, rendered_at: rendered_at)
    end

    def self.validate_arguments!(type, recipient, format, rendered_at)
      raise ArgumentError, "unknown letter type #{type.inspect}" unless TYPES.include?(type)
      raise ArgumentError, "unknown recipient #{recipient.inspect}" unless RECIPIENTS.include?(recipient)
      if format == :pdf
        raise UnsupportedFormatError, "PDF output is not available; use format: :html"
      end
      raise ArgumentError, "unknown format #{format.inspect}" unless FORMATS.include?(format)
      return if RENDERED_AT_CLASSES.any? { |klass| rendered_at.is_a?(klass) }

      raise ArgumentError, "rendered_at must be a Time, DateTime, or ActiveSupport::TimeWithZone"
    end
    private_class_method :validate_arguments!

    def initialize(tenant:, facility:, adapter:, library:)
      assign_explicit_scope!(tenant: tenant, facility: facility)
      @adapter = adapter || Corvid.adapter
      @library = library
    end

    def generate(type:, referral:, recipient:, rendered_at:)
      could_not_determine!("referral") if referral.nil?
      guard_referral!(referral)
      with_service_tenant do
        fields = build_fields(type, recipient, referral, rendered_at)
        build_letter(type, recipient, fields, rendered_at)
      end
    end

    private

    attr_reader :adapter, :library

    def build_fields(type, recipient, referral, rendered_at)
      record = persisted_referral(referral)
      require_status!(type, record[:status])
      patient_identifier = case_patient_identifier(record[:case_id])
      review = latest_finalized_review(record[:id])
      require_decision!(type, review)
      service_request = find_service_request(record[:referral_identifier], patient_identifier)

      fields = { "letter_date" => rendered_at.to_date }
      fields.merge!(recipient_fields(recipient, patient_identifier, service_request))
      fields.merge!(type == :authorization ? authorization_fields(record, review, service_request) : denial_fields(review, service_request))
      fields
    end

    def build_letter(type, recipient, fields, rendered_at)
      rendered = render(template_key(type, recipient), fields, rendered_at)
      Letter.new(
        type: type, recipient: recipient, format: :html, content_type: "text/html",
        content: Html.document(rendered.text, title: TITLES.fetch(type)), audit: rendered.audit
      )
    end

    def template_key(type, recipient)
      type == :authorization ? "prc_authorization_letter_#{recipient}" : "prc_denial_letter_#{recipient}"
    end

    # The renderer's messages name keys only, never values.
    def render(key, fields, rendered_at)
      PolicyTemplates::Renderer.new(library: library)
        .render(key, tenant: tenant, fields: fields, rendered_at: rendered_at)
    rescue PolicyTemplates::Error, ArgumentError => error
      raise CouldNotDetermineError, "letter could not be rendered: #{error.message}", cause: nil
    end

    # --- persisted records (tenant-filtered) ---------------------------------

    def persisted_referral(referral)
      values = PrcReferral.where(tenant_identifier: tenant, id: referral.id)
        .pick(:id, :status, :authorization_number, :case_id, :referral_identifier)
      could_not_determine!("referral record") if values.nil?

      %i[id status authorization_number case_id referral_identifier].zip(values).to_h
    end

    # Status that disagrees with the letter type is a determined no.
    def require_status!(type, status)
      return if status == REQUIRED_STATUS.fetch(type)

      raise DeterminedNoError, "referral status does not support a #{type} letter"
    end

    def case_patient_identifier(case_id)
      kase = Case.where(tenant_identifier: tenant, id: case_id).first
      could_not_determine!("case") if kase.nil?
      could_not_determine!("case patient") if kase.patient_identifier.blank?

      kase.patient_identifier
    end

    def require_decision!(type, review)
      type == :authorization ? require_authorizing_review!(review) : require_denying_review!(review)
    end

    # Latest finalized decision by committee date, then id.
    def latest_finalized_review(referral_id)
      CommitteeReview.where(tenant_identifier: tenant, prc_referral_id: referral_id)
        .where.not(decision: "pending")
        .order(committee_date: :desc, id: :desc)
        .first
    end

    # --- adapter reads ---------------------------------------------------------

    def find_service_request(referral_identifier, patient_identifier)
      could_not_determine!("service request") if referral_identifier.blank?
      request = adapter_read("service request") { adapter.find_referral(referral_identifier) }
      could_not_determine!("service request") if request.nil?
      unless request.patient_identifier.present? && request.patient_identifier.to_s == patient_identifier.to_s
        could_not_determine!("service request patient")
      end

      request
    end

    def recipient_fields(recipient, patient_identifier, service_request)
      patient_name = patient_display_name(patient_identifier)
      return { "recipient_name" => patient_name } if recipient == :member

      { "recipient_name" => provider_display_name(service_request), "patient_name" => patient_name }
    end

    def patient_display_name(patient_identifier)
      patient = adapter_read("patient") { adapter.find_patient(patient_identifier) }
      could_not_determine!("patient") if patient.nil?

      required_text(patient.display_name, "patient name")
    end

    def provider_display_name(service_request)
      identifier = service_request.requesting_provider_identifier
      could_not_determine!("requesting provider") if identifier.blank?
      practitioner = adapter_read("requesting provider") { adapter.find_practitioner(identifier) }
      could_not_determine!("requesting provider") if practitioner.nil?

      required_text(practitioner.display_name, "provider name")
    end

    def fetch_text(token, item)
      could_not_determine!(item) if token.blank?

      adapter_read(item) { adapter.fetch_text(token) }
    end

    # Adapter messages may hold PHI: name the item and drop the cause.
    def adapter_read(item)
      yield
    rescue NotImplementedError, StandardError
      raise CouldNotDetermineError, "#{item} could not be read", cause: nil
    end

    # --- authorization ---------------------------------------------------------

    # A later modified decision is a determined no; a later denial or
    # deferral contradicts the authorized status and could not be determined.
    def authorization_fields(record, review, service_request)
      {
        "authorization_number" => required_text(record[:authorization_number], "authorization number"),
        "approved_service" => required_text(service_request.service_requested, "approved service"),
        "conditions" => conditions_text(review)
      }
    end

    def require_authorizing_review!(review)
      return if review.nil? || review.decision == "approved"
      raise DeterminedNoError, "latest committee decision is modified" if review.decision == "modified"

      could_not_determine!("committee decision")
    end

    # No review, or no conditions token, is "None recorded". A token that
    # does not resolve to a non-empty list of non-blank strings fails closed.
    def conditions_text(review)
      return NONE_RECORDED if review.nil? || review.conditions_token.blank?

      items = fetch_text(review.conditions_token, "conditions")
      could_not_determine!("conditions") unless items.is_a?(Array) && items.any?

      items.map { |item| required_text(item, "conditions") }.join("; ")
    end

    # --- denial ----------------------------------------------------------------

    # No finalized review, or a latest one that is not a denial, contradicts
    # the denied status: could not determine.
    def require_denying_review!(review)
      could_not_determine!("denial decision") unless review&.decision == "denied"
    end

    def denial_fields(review, service_request)
      {
        "requested_service" => required_text(service_request.service_requested, "requested service"),
        "decision_date" => required_date(review.committee_date, "decision date"),
        "denial_reason" => required_text(fetch_text(review.rationale_token, "denial reason"), "denial reason"),
        "appeal_instructions" => required_text(
          fetch_text(review.appeal_instructions_token, "appeal instructions"), "appeal instructions"
        ),
        "appeal_deadline" => required_date(review.appeal_deadline, "appeal deadline")
      }
    end

    # --- values ----------------------------------------------------------------

    # A String with at least one visible character, collapsed to one line.
    def required_text(value, item)
      could_not_determine!(item) unless value.is_a?(String)
      single = PolicyTemplates.strip_text(value.gsub(LINE_BREAKS, " "))
      could_not_determine!(item) if PolicyTemplates.blank_text?(single)

      single
    rescue ArgumentError
      could_not_determine!(item)
    end

    def required_date(value, item)
      could_not_determine!(item) unless value.instance_of?(Date)

      value
    end

    def could_not_determine!(item)
      raise CouldNotDetermineError, "#{item} could not be determined", cause: nil
    end
  end
end
