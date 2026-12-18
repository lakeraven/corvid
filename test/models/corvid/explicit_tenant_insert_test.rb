# frozen_string_literal: true

require "test_helper"

# corvid#963: bulk insert on the confirmation tables writes each row's own
# tenant. It never takes the tenant from the ambient context and refuses a
# row for a different tenant than the ambient one.
class Corvid::ExplicitTenantInsertTest < ActiveSupport::TestCase
  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"

  def row(**overrides)
    now = Time.current
    {
      tenant_identifier: TENANT,
      requested_by_identifier: "usr_963_clerk",
      requesting_organization_identifier: "org_963_facility",
      lookup_method: "unspecified",
      answer: "could_not_determine",
      reason: "incomplete_request",
      created_at: now,
      updated_at: now
    }.merge(overrides)
  end

  test "both confirmation models use the explicit tenant insert" do
    assert_includes Corvid::CoverageConfirmation.ancestors, Corvid::ExplicitTenantInsert
    assert_includes Corvid::PrcReferralServiceLine.ancestors, Corvid::ExplicitTenantInsert
  end

  test "a row is written with its own tenant when no ambient tenant is set" do
    Corvid::CoverageConfirmation.insert_all([ row ])
    assert_equal [ TENANT ], Corvid::CoverageConfirmation.unscoped.pluck(:tenant_identifier)
  end

  test "a row for the ambient tenant is written" do
    with_tenant(TENANT) { Corvid::CoverageConfirmation.insert_all([ row ]) }
    assert_equal [ TENANT ], Corvid::CoverageConfirmation.unscoped.pluck(:tenant_identifier)
  end

  test "a row for a different tenant than the ambient one raises and writes nothing" do
    with_tenant(OTHER_TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) do
        Corvid::CoverageConfirmation.insert_all([ row ])
      end
    end
    assert_equal 0, Corvid::CoverageConfirmation.unscoped.count
  end

  test "a row without a tenant is refused, never filled from the ambient tenant" do
    with_tenant(TENANT) do
      assert_raises(ActiveRecord::NotNullViolation) do
        Corvid::CoverageConfirmation.insert_all([ row.except(:tenant_identifier) ])
      end
    end
  end

  # insert_all is not the only bulk path: the class-level insert, insert!,
  # insert_all!, upsert and upsert_all reach the default-scoped relation
  # directly. Each refuses a row for another tenant and writes its own.
  # The append-only audit table refuses upsert outright (see
  # coverage_confirmation_round2_test.rb), so upsert is checked on service
  # lines below.
  BULK_WRITERS = {
    insert_all!: ->(model, row) { model.insert_all!([ row ]) },
    insert: ->(model, row) { model.insert(row) },
    insert!: ->(model, row) { model.insert!(row) }
  }.freeze

  UPSERT_WRITERS = {
    upsert_all: ->(model, row) { model.upsert_all([ row ]) },
    upsert: ->(model, row) { model.upsert(row) }
  }.freeze

  def line_row(**overrides)
    referral = Corvid::TenantContext.with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pat_963_a", facility_identifier: "fac_963")
      Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: "fac_963", status: "authorized", authorization_number: "AUTH-963-0001"
      )
    end
    now = Time.current
    {
      tenant_identifier: TENANT, facility_identifier: "fac_963", prc_referral_id: referral.id,
      service_code: "SVC963", service_from: Date.new(2026, 7, 1), service_through: Date.new(2026, 7, 31),
      created_at: now, updated_at: now
    }.merge(overrides)
  end

  def line_tenants = Corvid::PrcReferralServiceLine.unscoped.pluck(:tenant_identifier)

  UPSERT_WRITERS.each do |name, writer|
    test "#{name} on service lines writes a row with its own tenant when no ambient tenant is set" do
      writer.call(Corvid::PrcReferralServiceLine, line_row)
      assert_equal [ TENANT ], line_tenants
    end

    test "#{name} on service lines writes a row for the ambient tenant" do
      row = line_row
      with_tenant(TENANT) { writer.call(Corvid::PrcReferralServiceLine, row) }
      assert_equal [ TENANT ], line_tenants
    end

    test "#{name} on service lines refuses a row for a different tenant than the ambient one" do
      row = line_row
      with_tenant(OTHER_TENANT) do
        assert_raises(Corvid::CrossTenantAccessError) { writer.call(Corvid::PrcReferralServiceLine, row) }
        assert_raises(Corvid::CrossTenantAccessError) do
          writer.call(Corvid::PrcReferralServiceLine, row.stringify_keys)
        end
      end
      assert_empty line_tenants
    end

    test "#{name} on service lines never fills a missing tenant from the ambient one" do
      row = line_row.except(:tenant_identifier)
      with_tenant(TENANT) do
        assert_raises(ActiveRecord::NotNullViolation) do
          ActiveRecord::Base.transaction(requires_new: true) do
            writer.call(Corvid::PrcReferralServiceLine, row)
          end
        end
      end
      assert_empty line_tenants
    end
  end

  BULK_WRITERS.each do |name, writer|
    test "#{name} writes a row with its own tenant when no ambient tenant is set" do
      writer.call(Corvid::CoverageConfirmation, row)
      assert_equal [ TENANT ], Corvid::CoverageConfirmation.unscoped.pluck(:tenant_identifier)
    end

    test "#{name} writes a row for the ambient tenant" do
      with_tenant(TENANT) { writer.call(Corvid::CoverageConfirmation, row) }
      assert_equal [ TENANT ], Corvid::CoverageConfirmation.unscoped.pluck(:tenant_identifier)
    end

    test "#{name} refuses a row for a different tenant than the ambient one" do
      with_tenant(OTHER_TENANT) do
        assert_raises(Corvid::CrossTenantAccessError) { writer.call(Corvid::CoverageConfirmation, row) }
      end
      assert_equal 0, Corvid::CoverageConfirmation.unscoped.count
    end

    test "#{name} never fills a missing tenant from the ambient one" do
      with_tenant(TENANT) do
        assert_raises(ActiveRecord::NotNullViolation) do
          ActiveRecord::Base.transaction(requires_new: true) do
            writer.call(Corvid::CoverageConfirmation, row.except(:tenant_identifier))
          end
        end
      end
      assert_equal 0, Corvid::CoverageConfirmation.unscoped.count
    end
  end

  test "a string-keyed row for a different tenant is refused by every bulk writer" do
    BULK_WRITERS.each_value do |writer|
      with_tenant(OTHER_TENANT) do
        assert_raises(Corvid::CrossTenantAccessError) do
          writer.call(Corvid::CoverageConfirmation, row.stringify_keys)
        end
      end
    end
    assert_equal 0, Corvid::CoverageConfirmation.unscoped.count
  end
end
