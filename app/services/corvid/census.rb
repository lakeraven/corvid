# frozen_string_literal: true

module Corvid
  # Admit/discharge census events (corvid#1163). Blank tenant raises first.
  # Refused results carry no event values. No payload is stored or logged.
  class Census
    ADMIT_KEYS = %i[type stay_identifier provider_token facility_identifier admitted_on role patient_token unit coverage_token].freeze
    DISCHARGE_KEYS = %i[type stay_identifier discharged_on facility_identifier].freeze
    ADMIT_FIELDS = %i[stay_identifier provider_token facility_identifier unit admitted_on role patient_token coverage_token].freeze

    Result = Struct.new(:applied, :reason, :entry, keyword_init: true) do
      def applied? = applied
    end

    class << self
      def apply(event)
        require_present_tenant!
        reason = event_reason(event)
        return refuse(reason) if reason

        event[:type] == :admit ? apply_admit(event) : apply_discharge(event)
      end

      def for_provider(provider_token, on:)
        require_present_tenant!
        raise ArgumentError, "malformed" unless CensusEntry.provider_token?(provider_token)
        raise ArgumentError, "malformed" unless CensusEntry.query_date?(on)

        date = parse_date(on)
        tenant_entries.where(provider_token: provider_token).where(admitted_on: ..date)
          .where("discharged_on IS NULL OR discharged_on >= ?", date)
      end

      private

      def require_present_tenant!
        tenant = Corvid.current_tenant_identifier
        return if CensusEntry.ascii_text?(tenant) && !tenant.blank?

        raise MissingTenantContextError, "current_tenant_identifier not set"
      end

      # Explicit tenant filter, independent of ambient unscoped or scoping.
      def tenant_entries
        CensusEntry.unscoped.where(tenant_identifier: Corvid.current_tenant_identifier)
      end

      def event_reason(event)
        return :invalid_event unless event.is_a?(::Hash)
        return :unexpected_field if event.keys.any? { |key| !key.is_a?(::Symbol) }
        return :unknown_event_type unless %i[admit discharge].include?(event[:type])
        return :unexpected_field unless allowed_keys?(event)
        return :missing_stay_identifier if stay_missing?(event[:stay_identifier])
        :invalid_stay_identifier unless CensusEntry.stay_identifier?(event[:stay_identifier])
      end

      def allowed_keys?(event)
        keys = event[:type] == :admit ? ADMIT_KEYS : DISCHARGE_KEYS
        (event.keys - keys).empty?
      end

      def stay_missing?(stay)
        stay.nil? || (CensusEntry.ascii_text?(stay) && stay.strip.empty?)
      end

      def apply_admit(event)
        reason = admit_field_reason(event)
        reason ? refuse(reason) : persist_admit(admit_attrs(event))
      end

      def admit_field_reason(event)
        return :invalid_provider_token unless CensusEntry.provider_token?(event[:provider_token])
        return :invalid_facility_identifier unless CensusEntry.identifier?(event[:facility_identifier])
        return :invalid_admitted_on unless CensusEntry.event_date?(event[:admitted_on])
        return :invalid_role unless role_value(event[:role])
        return :invalid_patient_token unless CensusEntry.vault_token?(event[:patient_token])
        return :invalid_unit unless optional?(:identifier?, event[:unit])
        :invalid_coverage_token unless optional?(:vault_token?, event[:coverage_token])
      end

      def optional?(predicate, value) = value.nil? || CensusEntry.public_send(predicate, value)

      def role_value(value)
        return value if CensusEntry::ROLES.include?(value)
        value.to_s if value.is_a?(::Symbol) && CensusEntry::ROLES.include?(value.to_s)
      end

      def admit_attrs(event)
        ADMIT_FIELDS.to_h { |field| [ field, event[field] ] }.merge(
          admitted_on: parse_date(event[:admitted_on]), role: role_value(event[:role])
        )
      end

      def persist_admit(attrs)
        existing = tenant_entries.find_by(stay_identifier: attrs[:stay_identifier])
        return reconcile_admit(existing, attrs) if existing

        create_admit(attrs)
      end

      def create_admit(attrs)
        entry = nil
        tenant = Corvid.current_tenant_identifier
        CensusEntry.transaction(requires_new: true) do
          CensusEntry.unscoped { entry = CensusEntry.create!(attrs.merge(tenant_identifier: tenant)) }
        end
        applied(entry)
      rescue ActiveRecord::RecordNotUnique
        existing = tenant_entries.find_by(stay_identifier: attrs[:stay_identifier])
        existing ? reconcile_admit(existing, attrs) : refuse(:stay_undetermined)
      end

      def reconcile_admit(entry, attrs)
        ADMIT_FIELDS.all? { |field| entry.public_send(field) == attrs[field] } ? applied(entry) : refuse(:conflicting_admit)
      end

      def apply_discharge(event)
        return refuse(:invalid_discharged_on) unless CensusEntry.event_date?(event[:discharged_on])

        facility = event[:facility_identifier]
        return refuse(:invalid_facility_identifier) unless optional?(:identifier?, facility)

        persist_discharge(event[:stay_identifier], parse_date(event[:discharged_on]), facility)
      end

      # A discharge with no admitted stay is refused (:unknown_stay) and
      # nothing is recorded, so the caller must redeliver it after the admit.
      def persist_discharge(stay, discharged_on, facility)
        CensusEntry.transaction do
          entry = tenant_entries.lock.find_by(stay_identifier: stay)
          next refuse(:unknown_stay) unless entry

          discharge_locked(entry, discharged_on, facility)
        end
      end

      def discharge_locked(entry, discharged_on, facility)
        return refuse(:facility_mismatch) if facility && entry.facility_identifier != facility
        return refuse(:invalid_discharged_on) if discharged_on < entry.admitted_on
        return applied(entry) if entry.discharged_on == discharged_on
        return refuse(:conflicting_discharge) if entry.discharged_on

        entry.update!(discharged_on: discharged_on)
        applied(entry)
      end

      def parse_date(value) = CensusEntry.coerce_date(value)

      def applied(entry) = Result.new(applied: true, reason: nil, entry: entry)
      def refuse(reason) = Result.new(applied: false, reason: reason, entry: nil)
    end
  end
end
