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
  #
  # Writes are fail closed on tenant, with the same guards as
  # ConceptMap (Corvid::ConceptMap::TenantWrites), and the same
  # exception: relation-level delete_all is not guarded. No context, or
  # an assigned or stored tenant other than the current context, raises
  # Corvid::ConceptMap::TenantWriteError (MissingTenantContextError for
  # no context) before a guarded write. Bulk writes may not assign
  # tenant_identifier or concept_map_id through update_only, and every
  # row's concept_map_id, cast as the column casts it, must name a map
  # of the current tenant. The database enforces the rest: a
  # composite foreign key on (concept_map_id, tenant_identifier) rejects
  # an element whose tenant differs from its map's tenant, so an element
  # of the current tenant can never point at another tenant's map.
  class ConceptMapElement < ::ActiveRecord::Base
    self.table_name = "corvid_concept_map_elements"

    include TenantScoped
    include Corvid::ConceptMap::TenantWrites

    # update_all may never assign these. An element is not moved to
    # another tenant or another map in bulk.
    TENANT_LOCKED_COLUMNS = %w[tenant_identifier concept_map_id].freeze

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

    # Every row's map must be a map of the current tenant, locked FOR
    # SHARE so its tenant cannot change before the insert. A row that
    # names another tenant is then sent unscoped, so the scope cannot
    # replace that tenant with the current one, and the composite
    # foreign key rejects it: its map is the current tenant's. If the
    # statement still returns (ON CONFLICT DO NOTHING skipped the row),
    # it is refused here and the savepoint discards anything written.
    def self.guard_bulk_insert(relation, attributes, options, upsert:)
      tenant = Corvid::ConceptMap::TenantWrites.current_tenant!(self)
      refuse_bulk_options!(options)
      rows = Corvid::ConceptMap::TenantWrites.rows(attributes)
      refuse_upsert_primary_key!(rows) if upsert
      refuse_scope_tenant!(relation, tenant)

      transaction(requires_new: true) do
        refuse_foreign_maps!(rows, relation)
        next yield if rows.none? { |row| Corvid::ConceptMap::TenantWrites.foreign_tenant_row?(row, tenant) }

        ::ActiveRecord::InsertAll.execute(unscoped, attributes, **options)
        raise Corvid::ConceptMap::TenantWriteError,
          "bulk write row tenant_identifier does not match the current tenant"
      end
    end

    # Map ids are cast as the insert casts them, so a String id of a
    # current-tenant map is accepted and one of another tenant's map is
    # not. A row with no map id is refused.
    def self.refuse_foreign_maps!(rows, relation)
      scoped_map_id = relation.scope_for_create["concept_map_id"]
      map_id_type = type_for_attribute("concept_map_id")
      map_ids = rows.map { |row| map_id_type.cast(row.fetch("concept_map_id", scoped_map_id)) }.uniq
      known = Corvid::ConceptMap.where(id: map_ids).lock("FOR SHARE").pluck(:id)
      return if (map_ids - known).empty?

      raise Corvid::ConceptMap::TenantWriteError, "concept_map_id is not a concept map of the current tenant"
    end
    private_class_method :refuse_foreign_maps!

    private

    # A new concept_map_id must name a map of the current tenant. The
    # composite foreign key would also reject it.
    def refuse_column_writes!(changes)
      return unless changes.key?("concept_map_id")
      return if Corvid::ConceptMap.where(id: changes["concept_map_id"]).exists?

      raise Corvid::ConceptMap::TenantWriteError, "concept_map_id is not a concept map of the current tenant"
    end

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
