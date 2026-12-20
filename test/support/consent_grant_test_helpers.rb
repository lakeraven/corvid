# frozen_string_literal: true

require_relative "db_constraint_helpers"

# Shared setup for the corvid#336 consent tests: one set of synthetic
# tenants, person and staff tokens, a clock pinned at NOW, and a grant
# window that is in force at NOW (GRANTED <= NOW < EXPIRES).
module ConsentGrantTestHelpers
  include DbConstraintHelpers

  GRANTOR = "tnt_336_a"
  GRANTEE = "tnt_336_b"
  THIRD = "tnt_336_c"
  PERSON = "per_336_x"
  STAFF = "stf_336_rec"
  REVOKER = "stf_336_rev"
  NOW = Time.utc(2026, 6, 15, 12, 0, 0)
  GRANTED = Time.utc(2026, 5, 1, 9, 0, 0)
  EXPIRES = Time.utc(2026, 11, 1, 9, 0, 0)

  def self.included(base)
    base.setup { travel_to(NOW) }
    base.teardown { travel_back }
  end

  # An unsaved grant from the ambient tenant to GRANTEE for PERSON.
  def build_grant(**attrs)
    Corvid::ConsentGrant.new(
      {
        person_identifier: PERSON,
        grantee_tenant_identifier: GRANTEE,
        purpose: "medical_care",
        granted_at: GRANTED,
        expires_at: EXPIRES,
        recorded_by_identifier: STAFF
      }.merge(attrs)
    )
  end

  def record(**attrs)
    build_grant(**attrs).tap(&:save!)
  end

  # The same grant as a row for insert_all, bypassing the model.
  def raw_row(overrides = {})
    {
      tenant_identifier: GRANTOR,
      person_identifier: PERSON,
      grantee_tenant_identifier: GRANTEE,
      purpose: "medical_care",
      granted_at: GRANTED,
      expires_at: EXPIRES,
      recorded_by_identifier: STAFF
    }.merge(overrides)
  end

  # The stored row's attributes, read past the tenant scope.
  def stored_row(id)
    Corvid::ConsentGrant.unscoped.find(id).attributes
  end

  # Yields the grant and asserts the stored row did not change.
  def assert_refused_and_unchanged(grant)
    before = stored_row(grant.id)
    yield grant
    assert_equal before, stored_row(grant.id)
  end
end
