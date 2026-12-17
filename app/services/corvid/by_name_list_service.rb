# frozen_string_literal: true

module Corvid
  # By-name list of people with an active case in one lifecycle status, and
  # when each was last touched.
  #
  # The tenant is explicit. A blank tenant raises MissingTenantContextError
  # and is never filled from TenantContext; a present ambient tenant that
  # differs raises CrossTenantAccessError. Every read filters on the
  # explicit tenant with default scopes ignored, so isolation does not rest
  # on ambient context. A non-String tenant raises ArgumentError, and the
  # caller's tenant and lifecycle_status strings are copied and frozen.
  #
  # A touchpoint is a completed task on one of the person's matching cases.
  # A completed task with a nil completed_at is not a touchpoint, and tasks
  # in any other status never count. With no touchpoint, last_touchpoint_at
  # is nil and last_touchpoint is "none recorded"; no other date stands in.
  # Otherwise last_touchpoint names the same instant as last_touchpoint_at.
  #
  # Read-only. Returned arrays are frozen. Inspection and pretty-print of a
  # Row omit the patient identifier, case ids and dates; the service shows
  # the lifecycle status only, never the tenant.
  class ByNameListService
    include ExplicitTenantScope

    NONE_RECORDED = "none recorded"

    Row = Data.define(
      :patient_identifier,
      :case_ids,
      :lifecycle_status,
      :last_touchpoint_at,
      :last_touchpoint
    ) do
      def inspect
        "#<#{self.class.name} lifecycle_status=#{lifecycle_status.inspect} " \
          "touchpoint_recorded=#{!last_touchpoint_at.nil?}>"
      end

      def to_s
        inspect
      end

      # PP would otherwise print every member, including the identifier
      # and the touchpoint date.
      def pretty_print(q)
        q.text(inspect)
      end
    end

    def initialize(tenant:, lifecycle_status:)
      validate_tenant_type!(tenant)
      assign_explicit_scope!(tenant: tenant&.dup&.freeze, facility: nil)
      @lifecycle_status = lifecycle_status
      validate_lifecycle_status!
      @lifecycle_status = @lifecycle_status.dup.freeze
    end

    def rows
      guard_ambient_tenant!

      case_ids_by_patient = matching_cases
      latest_by_case = latest_touchpoint_by_case(case_ids_by_patient.values.flatten)

      case_ids_by_patient
        .map { |patient, ids| row_for(patient, ids.sort.freeze, latest_by_case) }
        .sort_by { |row| sort_key(row) }
        .freeze
    end

    # Lifecycle status only. No tenant, no member rows.
    def inspect
      "#<#{self.class.name} lifecycle_status=#{@lifecycle_status.inspect}>"
    end

    def to_s
      inspect
    end

    def pretty_print(q)
      q.text(inspect)
    end

    private

    attr_reader :tenant, :facility

    # nil is left to assign_explicit_scope! (MissingTenantContextError).
    # Fixed message: the caller's value is not echoed.
    def validate_tenant_type!(tenant)
      return if tenant.nil? || tenant.instance_of?(::String)

      raise ArgumentError, "tenant must be a String"
    end

    # Fixed message: the caller's value is not echoed.
    def validate_lifecycle_status!
      return if @lifecycle_status.instance_of?(::String) && Case::LIFECYCLE_STATUSES.include?(@lifecycle_status)

      raise ArgumentError, "lifecycle_status must be one of Case::LIFECYCLE_STATUSES"
    end

    # { patient_identifier => [case_id, ...] } for active cases in the
    # requested lifecycle status, explicit tenant only.
    def matching_cases
      Case.unscoped
          .where(tenant_identifier: tenant, status: "active", lifecycle_status: @lifecycle_status)
          .pluck(:patient_identifier, :id)
          .each_with_object(Hash.new { |h, k| h[k] = [] }) { |(patient, id), acc| acc[patient] << id }
    end

    # { case_id => latest completed_at } over completed tasks with a
    # completed_at, explicit tenant only.
    def latest_touchpoint_by_case(case_ids)
      return {} if case_ids.empty?

      Task.unscoped
          .where(tenant_identifier: tenant, taskable_type: "Corvid::Case", taskable_id: case_ids, status: "completed")
          .where.not(completed_at: nil)
          .group(:taskable_id)
          .maximum(:completed_at)
    end

    def row_for(patient, ids, latest_by_case)
      latest = ids.filter_map { |id| latest_by_case[id] }.max
      Row.new(
        patient_identifier: patient,
        case_ids: ids,
        lifecycle_status: @lifecycle_status,
        last_touchpoint_at: latest,
        last_touchpoint: latest.nil? ? NONE_RECORDED : render_touchpoint(latest)
      )
    end

    # Microsecond digits only when the instant has a fractional part, so
    # Time.iso8601 of the string is exactly last_touchpoint_at.
    def render_touchpoint(at)
      at.iso8601(at.subsec.zero? ? 0 : 6)
    end

    # No touchpoint first, then ascending touchpoint, ties by identifier.
    def sort_key(row)
      at = row.last_touchpoint_at
      [ at.nil? ? 0 : 1, at.to_r, row.patient_identifier ]
    end
  end
end
