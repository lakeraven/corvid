# frozen_string_literal: true

module Corvid
  # A tenant-scoped inventory row for a resource that can be handed out in
  # units: a housing unit, a treatment bed, an in-home support slot
  # (corvid#334). capacity is how many units exist; occupied is how many are
  # taken. resource_identifier is an opaque external identifier, unique
  # within a tenant.
  #
  # claim! and release! move occupied with one conditional UPDATE in the
  # database, so the decision is made by the row as it is when the update
  # runs, never by this object's in-memory occupied. The
  # corvid_resources_* check constraints keep 0 <= occupied <= capacity even
  # if a capacity change races a claim; the model validations are a
  # convenience on top of that guarantee. occupied is read-only after create.
  #
  # Tenant handling fails closed: with no tenant context both methods raise
  # MissingTenantContextError, and a row that belongs to another tenant (or
  # no longer exists) raises ActiveRecord::RecordNotFound. Neither changes
  # anything.
  class Resource < Corvid::ApplicationRecord
    self.table_name = "corvid_resources"

    include TenantScoped

    # Raised by claim! when fewer than the requested units are free.
    class CapacityExhausted < StandardError; end

    # Raised by release! when fewer than the requested units are occupied.
    class ReleaseExceedsOccupancy < StandardError; end

    # capacity and occupied are PostgreSQL integer columns, so no claim or
    # release can move more units than this.
    MAX_UNITS = 2_147_483_647

    # occupied is set once at create; afterwards only claim! and release!
    # move it, so a stale copy can never write back an old count over
    # concurrent claims (assigning it on a saved record raises).
    attr_readonly :occupied

    validates :resource_identifier, presence: true
    validates :resource_identifier, uniqueness: { scope: :tenant_identifier }, if: -> { resource_identifier.present? }
    validates :capacity, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_UNITS }
    validates :occupied, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
    validate :resource_type_registered
    validate :occupied_within_capacity

    # Units free on this copy of the row. It may be stale; claim! and
    # release! never rely on it.
    def available
      capacity - occupied
    end

    # Takes units from the resource. Returns true on success and refreshes
    # this record from the row the UPDATE wrote, which discards unsaved
    # attribute changes on it. Raises CapacityExhausted when fewer than units
    # are free; RecordNotFound when the row is gone or belongs to another
    # tenant; ArgumentError for units that are not an Integer from 1 to
    # MAX_UNITS or for an unsaved record. If an enclosing transaction rolls
    # back, the database reverts but this object keeps the new occupied; the
    # next claim! or release! still decides from the database.
    def claim!(units = 1)
      move_occupied!(units, :claim)
    end

    # Returns units to the resource. Raises ReleaseExceedsOccupancy when
    # fewer than units are occupied; otherwise the same rules as claim!.
    def release!(units = 1)
      move_occupied!(units, :release)
    end

    private

    def move_occupied!(units, direction)
      unless units.is_a?(Integer) && units >= 1 && units <= MAX_UNITS
        raise ArgumentError, "units must be an Integer between 1 and #{MAX_UNITS}, got #{units.inspect}"
      end
      raise not_found if destroyed?
      raise ArgumentError, "cannot #{direction} units on an unsaved resource" unless persisted?

      tenant = current_tenant_for_row!
      # The write and the follow-up check bypass the query cache (on in every
      # request and job): a cached UPDATE would return a row without running,
      # and a cached answer would re-decide from old data. The cache is then
      # cleared so later reads in the request see the new occupied.
      row, visible = self.class.connection.uncached do
        written = update_occupied_returning(units, direction, tenant)
        [ written, written || self.class.where(id: id, tenant_identifier: tenant).exists? ]
      end
      self.class.connection.clear_query_cache

      if row.nil?
        # Could not determine (row gone or not visible) is not the same as
        # determined no (not enough units); tell them apart with a fresh,
        # tenant-filtered read.
        raise not_found unless visible
        raise CapacityExhausted, "resource #{id} has fewer than #{units} unit(s) available" if direction == :claim

        raise ReleaseExceedsOccupancy, "resource #{id} has fewer than #{units} unit(s) occupied"
      end

      # The UPDATE returned the row it wrote, so there is no second read that
      # could fail after the unit has moved or see another tenant's row.
      fresh = self.class.instantiate(row)
      @attributes = fresh.instance_variable_get(:@attributes)
      clear_changes_information
      true
    end

    # One statement: the conditional UPDATE, filtered by id and the explicit
    # tenant, returning the written row (nil when no row matched).
    def update_occupied_returning(units, direction, tenant)
      sql =
        if direction == :claim
          "UPDATE corvid_resources SET occupied = occupied + ?, updated_at = ? " \
            "WHERE id = ? AND tenant_identifier = ? AND capacity - occupied >= ? RETURNING *"
        else
          "UPDATE corvid_resources SET occupied = occupied - ?, updated_at = ? " \
            "WHERE id = ? AND tenant_identifier = ? AND occupied >= ? RETURNING *"
        end
      binds = [ units, Time.current, id, tenant, units ]
      self.class.connection.select_one(self.class.sanitize_sql_array([ sql, *binds ]), "Corvid::Resource #{direction}")
    end

    def not_found
      ActiveRecord::RecordNotFound.new("Corvid::Resource #{id} not found for the current tenant", self.class.name, "id", id)
    end

    # The current tenant, read explicitly. Raises when the tenant context is
    # unset or names a different tenant from the record.
    def current_tenant_for_row!
      tenant = Corvid::TenantContext.current_tenant_identifier
      raise Corvid::MissingTenantContextError, "current_tenant_identifier not set for #{self.class.name}" unless tenant
      raise not_found unless tenant == tenant_identifier

      tenant
    end

    def resource_type_registered
      return if Corvid::ResourceTypeRegistry.registered?(resource_type)

      errors.add(:resource_type, :inclusion, value: resource_type)
    end

    def occupied_within_capacity
      return unless capacity.is_a?(Integer) && occupied.is_a?(Integer)
      return if occupied <= capacity

      errors.add(:occupied, :less_than_or_equal_to, count: capacity)
    end
  end
end
