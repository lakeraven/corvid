# frozen_string_literal: true

module Corvid
  # A tenant-scoped FHIR ConceptMap: one canonical url (and optional
  # version) from a source code system to a different target code system.
  #
  # version nil means the map is unversioned. Two unversioned maps with
  # the same tenant and url are the same map and are refused. When
  # version is present it is a non-blank String equal to its own strip.
  # name nil means no name was recorded.
  #
  # Absence of elements is not a translation. No element for a code
  # means no mapping was recorded, never that the code is equivalent
  # to another code. A nil target code on an element is allowed only
  # when equivalence is unmatched, and that is an explicit non-match.
  #
  # url, status, source_system, and target_system must be Strings equal
  # to their own strip. version is nil or a non-blank String equal to
  # its own strip. A number, a symbol, or a padded value is refused,
  # not coerced and not stored trimmed.
  class ConceptMap < ::ActiveRecord::Base
    self.table_name = "corvid_concept_maps"

    include TenantScoped

    # FHIR publication-status, in the order the terminology tests pin.
    # Same set as corvid_concept_maps_status_check.
    STATUSES = %w[draft active retired unknown].freeze

    has_many :elements,
      class_name: "Corvid::ConceptMapElement",
      dependent: :destroy,
      inverse_of: :concept_map

    validates :url, :status, :source_system, :target_system, presence: true
    validates :status, inclusion: { in: STATUSES }
    validates :url, uniqueness: { scope: [ :tenant_identifier, :version ] }
    validate :exact_required_strings
    validate :exact_version
    validate :systems_differ

    private

    EXACT_STRINGS = %i[url status source_system target_system].freeze

    def exact_required_strings
      EXACT_STRINGS.each { |attribute| refuse_unless_exact_string(attribute) }
    end

    def exact_version
      refuse_unless_exact_string(:version)
    end

    # Nil is allowed here. Required columns reject it separately via
    # presence. Anything else must be a non-blank String equal to its
    # own strip, read before the string column casts a number or a
    # symbol into text.
    def refuse_unless_exact_string(attribute)
      raw = public_send(:"#{attribute}_before_type_cast")
      return if raw.nil?
      return if raw.instance_of?(::String) && !raw.empty? && raw == raw.strip

      errors.add(attribute, "must be a non-blank String equal to its own strip")
    end

    def systems_differ
      source = source_system_before_type_cast
      target = target_system_before_type_cast
      return unless source.instance_of?(::String) && target.instance_of?(::String)
      return unless source == target

      errors.add(:target_system, "must differ from source_system")
    end
  end
end
