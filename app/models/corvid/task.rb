# frozen_string_literal: true

module Corvid
  class Task < ::ActiveRecord::Base
    self.table_name = "corvid_tasks"

    include TenantScoped

    # corvid#901: Community Health Representative work types. A nil task_type
    # is an untyped Task.
    CHR_TASK_TYPES = %w[home_visit transport outreach education].freeze

    # Raised when a task type cannot be used. reason says whether the system
    # could not determine the type (nil or blank) or determined it is not a
    # CHR type (any other value outside CHR_TASK_TYPES).
    class InvalidTaskType < ArgumentError
      attr_reader :reason

      REASONS = %i[could_not_determine determined_no].freeze

      def initialize(reason)
        raise ArgumentError, "reason must be one of #{REASONS.inspect}, got #{reason.inspect}" unless REASONS.include?(reason)

        @reason = reason
        super(
          case reason
          when :could_not_determine then "task type could not be determined (nil or blank)"
          when :determined_no then "task type determined not to be a CHR task type"
          end
        )
      end
    end

    belongs_to :taskable, polymorphic: true

    enum :status, { pending: "pending", in_progress: "in_progress", completed: "completed", cancelled: "cancelled", on_hold: "on_hold" }
    enum :priority, { routine: "routine", urgent: "urgent", asap: "asap", stat: "stat" }, prefix: :priority

    validates :description, presence: true
    validate :taskable_in_same_tenant
    validate :task_type_known

    scope :incomplete, -> { where(status: %w[pending in_progress]) }
    scope :overdue, -> { incomplete.where("due_at < ?", Time.current) }
    scope :unassigned, -> { where(assignee_identifier: nil) }
    scope :for_assignee, ->(identifier) { where(assignee_identifier: identifier) }
    scope :due_soon, ->(days = 7) { incomplete.where("due_at <= ?", days.days.from_now) }
    scope :milestones, -> { where.not(milestone_key: nil) }
    scope :required_milestones, -> { milestones.where(required: true) }

    before_save :set_completed_at, if: :status_changed_to_completed?

    def assignee
      Corvid.adapter.find_practitioner(assignee_identifier) if assignee_identifier.present?
    end

    def assign_to!(practitioner_identifier)
      update!(assignee_identifier: practitioner_identifier)
    end

    def unassign!
      update!(assignee_identifier: nil)
    end

    # FHIR status mapping
    FHIR_STATUS_MAP = {
      "pending" => "requested",
      "in_progress" => "in-progress",
      "completed" => "completed",
      "cancelled" => "cancelled",
      "on_hold" => "on-hold"
    }.freeze

    FHIR_STATUS_REVERSE_MAP = FHIR_STATUS_MAP.invert.transform_values { |v| v.tr("-", "_") }.freeze

    def incomplete?
      !completed? && !cancelled?
    end

    def overdue?
      incomplete? && due_at.present? && due_at < Time.current
    end

    def milestone?
      milestone_key.present?
    end

    def chr_work?
      CHR_TASK_TYPES.include?(task_type)
    end

    # Keys a caller may not pass through record_chr_work!'s attrs: the type
    # comes only from the task_type keyword, and the scope only from taskable.
    CHR_WORK_RESERVED_KEYS = %w[
      task_type tenant_identifier facility_identifier taskable taskable_id taskable_type
    ].freeze

    def self.record_chr_work!(taskable:, description:, task_type: nil, **attrs)
      reserved = attrs.keys.map(&:to_s) & CHR_WORK_RESERVED_KEYS
      if reserved.any?
        raise ArgumentError,
          "#{reserved.join(', ')} must not be passed in attrs; type comes from the task_type keyword and scope from the taskable"
      end

      tenant_identifier = chr_work_tenant_identifier!(taskable)
      task_type = resolve_chr_task_type!(task_type)
      create!(
        taskable: taskable, description: description, **attrs,
        task_type: task_type,
        tenant_identifier: tenant_identifier,
        facility_identifier: (taskable.facility_identifier if taskable.respond_to?(:facility_identifier))
      )
    end

    # The taskable's tenant, which must be a present String equal to the
    # current tenant context. Missing data never confers a tenant.
    def self.chr_work_tenant_identifier!(taskable)
      taskable_tenant = taskable.respond_to?(:tenant_identifier) ? taskable.tenant_identifier : nil
      context_tenant = Corvid::TenantContext.current_tenant_identifier
      unless taskable_tenant.is_a?(String) && taskable_tenant.present? &&
             context_tenant.is_a?(String) && context_tenant.present?
        raise ArgumentError, "tenant could not be determined"
      end
      raise ArgumentError, "tenant does not match the current tenant context" unless taskable_tenant == context_tenant

      taskable_tenant
    end
    private_class_method :chr_work_tenant_identifier!

    def self.of_task_type(task_type, tenant_identifier:)
      unless tenant_identifier.is_a?(String) && tenant_identifier.present?
        raise ArgumentError, "tenant could not be determined"
      end
      unless tenant_identifier == Corvid::TenantContext.current_tenant_identifier
        raise ArgumentError, "tenant does not match the current tenant context"
      end

      task_type = resolve_chr_task_type!(task_type)
      where(tenant_identifier: tenant_identifier, task_type: task_type)
    end

    def self.resolve_chr_task_type!(task_type)
      raise InvalidTaskType, :could_not_determine if task_type.blank?

      # Judge the value the way the attribute will store it (a string).
      stored = task_type.to_s
      raise InvalidTaskType, :determined_no unless CHR_TASK_TYPES.include?(stored)

      stored
    end
    private_class_method :resolve_chr_task_type!

    def self.from_fhir_attributes(fhir_resource)
      attrs = {}
      attrs[:description] = fhir_resource.description if fhir_resource.respond_to?(:description)
      attrs[:priority] = fhir_resource.priority if fhir_resource.respond_to?(:priority) && fhir_resource.priority

      if fhir_resource.respond_to?(:status) && fhir_resource.status
        mapped = FHIR_STATUS_REVERSE_MAP[fhir_resource.status]
        attrs[:status] = mapped if mapped
      end

      if fhir_resource.respond_to?(:owner) && fhir_resource.owner
        assignee_identifier = Corvid::FhirReference.id_from(
          fhir_resource.owner.reference, type: "Practitioner"
        )
        attrs[:assignee_identifier] = assignee_identifier if assignee_identifier
      end

      if fhir_resource.respond_to?(:executionPeriod) && fhir_resource.executionPeriod
        end_date = fhir_resource.executionPeriod.end
        attrs[:due_at] = Time.zone.parse(end_date.to_s) if end_date.present?
      end

      attrs
    end

    def fhir_status
      FHIR_STATUS_MAP[status.to_s] || status.to_s
    end

    def to_fhir
      {
        resourceType: "Task",
        id: id&.to_s,
        status: fhir_status,
        intent: "order",
        priority: priority,
        description: description,
        focus: taskable_type.present? ? { reference: "#{fhir_taskable_type}/#{taskable_id}" } : nil,
        owner: assignee_identifier.present? ? { reference: "Practitioner/#{assignee_identifier}" } : nil,
        executionPeriod: due_at.present? ? { end: due_at.to_date.iso8601 } : nil,
        authoredOn: created_at&.iso8601,
        lastModified: updated_at&.iso8601
      }.compact
    end

    private

    def fhir_taskable_type
      case taskable_type
      when "Corvid::Case" then "EpisodeOfCare"
      when "Corvid::PrcReferral" then "ServiceRequest"
      else taskable_type
      end
    end

    def task_type_known
      return if task_type.nil? || CHR_TASK_TYPES.include?(task_type)

      if task_type.blank?
        errors.add(:task_type, :blank)
      else
        errors.add(:task_type, :inclusion, value: task_type)
      end
    end

    def taskable_in_same_tenant
      return unless taskable && tenant_identifier && taskable.respond_to?(:tenant_identifier)
      return if taskable.tenant_identifier == tenant_identifier

      errors.add(:taskable, "must belong to the same tenant")
    end

    def status_changed_to_completed?
      status_changed? && completed?
    end

    def set_completed_at
      self.completed_at ||= Time.current
    end
  end
end
