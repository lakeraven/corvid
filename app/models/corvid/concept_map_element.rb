# frozen_string_literal: true

module Corvid
  # One source code on a ConceptMap, and the target it records.
  #
  # No element for a code means no mapping was recorded. It is never a
  # determination that the code is equivalent to another code. A nil
  # target_code is allowed only when equivalence is "unmatched", and
  # that row is an explicit non-match, not an equivalent target.
  # source_display, target_display, and comment are nil when nothing
  # was recorded.
  #
  # source_code, and target_code when equivalence is not unmatched,
  # must be Strings equal to their own strip. A number, a symbol, or a
  # padded value is refused, not coerced and not stored trimmed. The
  # element's tenant is the map's tenant.
  class ConceptMapElement < ::ActiveRecord::Base
    self.table_name = "corvid_concept_map_elements"

    include TenantScoped

    # FHIR R4 ConceptMapEquivalence, in the order the terminology tests pin.
    # Same set as corvid_concept_map_elements_equivalence_check.
    EQUIVALENCES = %w[
      relatedto equivalent equal wider subsumes narrower specializes inexact unmatched disjoint
    ].freeze

    belongs_to :concept_map, class_name: "Corvid::ConceptMap", inverse_of: :elements

    validates :source_code, :equivalence, presence: true
    validates :equivalence, inclusion: { in: EQUIVALENCES }
    validates :source_code, uniqueness: { scope: [ :concept_map_id, :target_code ] }
    validate :source_code_exact
    validate :equivalence_exact
    validate :target_code_rules
    validate :tenant_matches_concept_map

    private

    def source_code_exact
      refuse_unless_exact_string(:source_code)
    end

    # Inclusion sees the cast value, so a symbol that stringifies into
    # a known code would otherwise pass. The raw value must already be
    # one of the codes.
    def equivalence_exact
      raw = equivalence_before_type_cast
      return if raw.nil?
      return if raw.instance_of?(::String) && EQUIVALENCES.include?(raw)

      errors.add(:equivalence, "is not a ConceptMapEquivalence code")
    end

    def target_code_rules
      if equivalence == "unmatched"
        errors.add(:target_code, "must be nil when unmatched") unless target_code_before_type_cast.nil?
        return
      end

      raw = target_code_before_type_cast
      if raw.nil?
        errors.add(:target_code, "can't be blank")
        return
      end

      return if raw.instance_of?(::String) && !raw.empty? && raw == raw.strip

      errors.add(:target_code, "must be a non-blank String equal to its own strip")
    end

    def tenant_matches_concept_map
      map = concept_map
      return if map.nil?
      return if tenant_identifier == map.tenant_identifier

      errors.add(:tenant_identifier, "must match the concept map tenant")
    end

    def refuse_unless_exact_string(attribute)
      raw = public_send(:"#{attribute}_before_type_cast")
      return if raw.nil?
      return if raw.instance_of?(::String) && !raw.empty? && raw == raw.strip

      errors.add(attribute, "must be a non-blank String equal to its own strip")
    end
  end
end
