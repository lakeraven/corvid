# frozen_string_literal: true

require "test_helper"

# corvid#414 (slice 1): tenant-scoped, versioned PRC delivery area records.
class Corvid::PrcDeliveryAreaVersionTest < ActiveSupport::TestCase
  TENANT = "tnt_414"
  OTHER_TENANT = "tnt_414_other"
  PRG_A = "prg_414_a"
  PRG_B = "prg_414_b"
  STAFF = "staff_414_1"

  BASIS_CFR = "42 CFR 136.22 synthetic test citation"
  BASIS_FR = "Federal Register synthetic redesignation notice"
  BASIS_STAT = "statutory expansion synthetic basis"

  setup do
    if defined?(Corvid::PrcDeliveryAreaVersion)
      Corvid::PrcDeliveryAreaVersion.unscoped.delete_all
    end
  end

  def build_version(**attrs)
    Corvid::PrcDeliveryAreaVersion.new(
      {
        program_identifier: PRG_A,
        basis_kind: "cfr_136_22",
        basis_citation: BASIS_CFR,
        effective_on: Date.new(2025, 1, 1),
        expires_on: nil,
        county_fips_codes: %w[99001 99002],
        recorded_by_identifier: STAFF
      }.merge(attrs)
    )
  end

  def record_version(**attrs)
    build_version(**attrs).tap(&:save!)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(overrides = {})
    now = Time.current
    {
      tenant_identifier: TENANT,
      program_identifier: PRG_A,
      basis_kind: "cfr_136_22",
      basis_citation: BASIS_CFR,
      effective_on: Date.new(2025, 1, 1),
      expires_on: nil,
      county_fips_codes: %w[99001 99002],
      recorded_by_identifier: STAFF,
      created_at: now,
      updated_at: now
    }.merge(overrides)
  end

  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  # -- constants and schema -------------------------------------------------

  test "basis kinds are exactly the pinned list" do
    assert_equal %w[cfr_136_22 federal_register_redesignation statutory_expansion],
                 Corvid::PrcDeliveryAreaVersion::BASIS_KINDS
  end

  test "table is corvid_prc_delivery_area_versions with the pinned columns" do
    assert_equal "corvid_prc_delivery_area_versions", Corvid::PrcDeliveryAreaVersion.table_name
    expected = %w[
      id tenant_identifier program_identifier county_fips_codes basis_kind
      basis_citation effective_on expires_on recorded_by_identifier created_at updated_at
    ]
    assert_equal expected.sort, Corvid::PrcDeliveryAreaVersion.column_names.sort
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::PrcDeliveryAreaVersion.first
    end
  end

  # -- happy path -----------------------------------------------------------

  test "a valid open-ended version persists under tenant context" do
    with_tenant(TENANT) do
      version = record_version
      assert version.persisted?
      assert_equal TENANT, version.tenant_identifier
      assert_equal %w[99001 99002], version.county_fips_codes
      assert_nil version.expires_on
    end
  end

  test "all basis kinds are accepted" do
    with_tenant(TENANT) do
      assert record_version(
        basis_kind: "cfr_136_22", basis_citation: BASIS_CFR,
        effective_on: Date.new(2024, 1, 1), expires_on: Date.new(2024, 12, 31)
      ).persisted?
      assert record_version(
        basis_kind: "federal_register_redesignation", basis_citation: BASIS_FR,
        effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 12, 31)
      ).persisted?
      assert record_version(
        basis_kind: "statutory_expansion", basis_citation: BASIS_STAT,
        effective_on: Date.new(2026, 1, 1)
      ).persisted?
    end
  end

  # -- required attributes --------------------------------------------------

  test "program_identifier is required and non-blank" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        version = build_version(program_identifier: blank)
        refute version.save, "program #{blank.inspect} should be refused"
        assert version.errors[:program_identifier].any?
      end
      assert_equal 0, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "basis_citation is required and non-blank" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        version = build_version(basis_citation: blank)
        refute version.save
        assert version.errors[:basis_citation].any?
      end
    end
  end

  test "recorded_by_identifier is required and non-blank" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        version = build_version(recorded_by_identifier: blank)
        refute version.save
        assert version.errors[:recorded_by_identifier].any?
      end
    end
  end

  test "effective_on is required" do
    with_tenant(TENANT) do
      version = build_version(effective_on: nil)
      refute version.save
      assert version.errors[:effective_on].any?
    end
  end

  test "an unknown basis_kind is invalid" do
    with_tenant(TENANT) do
      version = build_version(basis_kind: "informal_memo")
      refute version.save
      assert version.errors[:basis_kind].any?
      assert_equal 0, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  # -- county_fips_codes ----------------------------------------------------

  test "county_fips_codes must be non-empty" do
    with_tenant(TENANT) do
      version = build_version(county_fips_codes: [])
      refute version.save
      assert version.errors[:county_fips_codes].any?
    end
  end

  test "each county fips must be exactly five ascii digits with no duplicates" do
    with_tenant(TENANT) do
      bad_lists = [
        %w[9901],
        %w[990011],
        %w[99O01],
        [ " 99001" ],
        [ nil ],
        %w[99001 99001]
      ]
      bad_lists.each do |codes|
        version = build_version(county_fips_codes: codes)
        refute version.save, "county_fips_codes #{codes.inspect} should be refused"
        assert version.errors[:county_fips_codes].any?
      end
      assert_equal 0, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  # -- effective range ------------------------------------------------------

  test "expires_on when present must be on or after effective_on" do
    with_tenant(TENANT) do
      version = build_version(
        effective_on: Date.new(2025, 6, 1),
        expires_on: Date.new(2025, 5, 31)
      )
      refute version.save
      assert version.errors[:expires_on].any?
    end
  end

  test "expires_on may equal effective_on" do
    with_tenant(TENANT) do
      day = Date.new(2025, 3, 1)
      version = record_version(effective_on: day, expires_on: day)
      assert_equal day, version.expires_on
    end
  end

  # -- non-overlapping versions --------------------------------------------

  test "two versions for the same tenant and program cannot overlap in range" do
    with_tenant(TENANT) do
      record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )
      overlapping = build_version(
        effective_on: Date.new(2025, 6, 1),
        expires_on: Date.new(2026, 6, 30)
      )
      refute overlapping.save
      assert overlapping.errors.any?
      assert_equal 1, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "adjacent closed and open versions for the same program do not overlap" do
    with_tenant(TENANT) do
      record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )
      successor = build_version(
        effective_on: Date.new(2026, 1, 1),
        expires_on: nil,
        county_fips_codes: %w[99002 99003]
      )
      assert successor.save, successor.errors.full_messages.inspect
      assert_equal 2, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "overlapping dates are allowed for a different program in the same tenant" do
    with_tenant(TENANT) do
      record_version(program_identifier: PRG_A, effective_on: Date.new(2025, 1, 1), expires_on: nil)
      other_program = build_version(
        program_identifier: PRG_B,
        effective_on: Date.new(2025, 1, 1),
        expires_on: nil
      )
      assert other_program.save, other_program.errors.full_messages.inspect
    end
  end

  test "overlapping dates are allowed for the same program in another tenant" do
    with_tenant(TENANT) do
      record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
    end
    with_tenant(OTHER_TENANT) do
      foreign = build_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      assert foreign.save, foreign.errors.full_messages.inspect
    end
  end

  # -- immutability ---------------------------------------------------------

  test "persisted versions refuse changes to pinned immutable attributes" do
    with_tenant(TENANT) do
      version = record_version(county_fips_codes: %w[99001])

      assert refused? { version.update(county_fips_codes: %w[99002]) }
      assert refused? { version.update(basis_kind: "statutory_expansion") }
      assert refused? { version.update(basis_citation: "changed citation") }
      assert refused? { version.update(effective_on: Date.new(2024, 1, 1)) }
      assert refused? { version.update(program_identifier: PRG_B) }
      assert refused? { version.update(tenant_identifier: OTHER_TENANT) }
      assert refused? { version.update(recorded_by_identifier: "staff_414_2") }

      fresh = Corvid::PrcDeliveryAreaVersion.find(version.id)
      assert_equal %w[99001], fresh.county_fips_codes
      assert_equal PRG_A, fresh.program_identifier
    end
  end

  test "expires_on may be set once on an open version to close it" do
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      assert version.update(expires_on: Date.new(2025, 12, 31))
      assert_equal Date.new(2025, 12, 31), version.reload.expires_on
    end
  end

  test "expires_on cannot be changed after it has been set" do
    with_tenant(TENANT) do
      version = record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )
      assert refused? { version.update(expires_on: Date.new(2025, 6, 30)) }
      assert_equal Date.new(2025, 12, 31), version.reload.expires_on
    end
  end

  test "a second open version for the same program is refused" do
    with_tenant(TENANT) do
      record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      second_open = build_version(effective_on: Date.new(2026, 1, 1), expires_on: nil)
      refute second_open.save
      assert second_open.errors.any?
      assert_equal 1, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "a bounded version inside an open version's range is refused" do
    with_tenant(TENANT) do
      record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      bounded = build_version(
        effective_on: Date.new(2026, 1, 1),
        expires_on: Date.new(2026, 12, 31)
      )
      refute bounded.save
      assert bounded.errors.any?
      assert_equal 1, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "a bounded version before an open version's start is accepted" do
    with_tenant(TENANT) do
      record_version(effective_on: Date.new(2026, 1, 1), expires_on: nil)
      earlier = build_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )
      assert earlier.save, earlier.errors.full_messages.inspect
      assert_equal 2, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "a version that starts before and runs into an open version is refused" do
    with_tenant(TENANT) do
      record_version(effective_on: Date.new(2026, 1, 1), expires_on: nil)
      overlapping = build_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2026, 1, 1)
      )
      refute overlapping.save
      assert overlapping.errors.any?
      assert_equal 1, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "closing an open version lets its successor be recorded" do
    with_tenant(TENANT) do
      open_version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      successor = build_version(effective_on: Date.new(2026, 1, 1), expires_on: nil)
      refute successor.save
      assert open_version.update(expires_on: Date.new(2025, 12, 31))
      assert successor.save, successor.errors.full_messages.inspect
      assert_equal 2, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "an open version starting before an existing bounded version is refused" do
    with_tenant(TENANT) do
      record_version(
        effective_on: Date.new(2026, 1, 1),
        expires_on: Date.new(2026, 12, 31)
      )
      open_version = build_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      refute open_version.save
      assert open_version.errors.any?
      assert_equal 1, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "a persisted version cannot be destroyed" do
    with_tenant(TENANT) do
      version = record_version
      assert refused? { version.destroy }
      assert refused? { version.destroy! }
      assert Corvid::PrcDeliveryAreaVersion.exists?(version.id)
    end
  end

  # -- database constraints -------------------------------------------------

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      Corvid::PrcDeliveryAreaVersion.insert_all([ raw_row ])
      assert_equal 1, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "the database rejects an empty county_fips_codes array" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::PrcDeliveryAreaVersion.insert_all([ raw_row(county_fips_codes: []) ]) }
      assert_equal 0, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "the database rejects expires_on before effective_on" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::PrcDeliveryAreaVersion.insert_all(
          [ raw_row(effective_on: Date.new(2025, 6, 1), expires_on: Date.new(2025, 5, 1)) ]
        )
      end
    end
  end

  test "the database rejects a basis_kind outside the list" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::PrcDeliveryAreaVersion.insert_all([ raw_row(basis_kind: "memo") ]) }
    end
  end

  test "the database rejects a blank basis_citation" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::PrcDeliveryAreaVersion.insert_all([ raw_row(basis_citation: "") ]) }
    end
  end

  # -- effective_on_date scope ----------------------------------------------

  test "effective_on_date returns versions active on the given date" do
    with_tenant(TENANT) do
      active = record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )
      record_version(
        effective_on: Date.new(2026, 1, 1),
        expires_on: nil,
        county_fips_codes: %w[99003]
      )

      on_mid = Corvid::PrcDeliveryAreaVersion.effective_on_date(Date.new(2025, 6, 15)).to_a
      assert_equal [ active.id ], on_mid.map(&:id)

      on_last = Corvid::PrcDeliveryAreaVersion.effective_on_date(Date.new(2025, 12, 31)).to_a
      assert_equal [ active.id ], on_last.map(&:id)
    end
  end

  test "effective_on_date excludes versions before effective_on or after expires_on" do
    with_tenant(TENANT) do
      record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )
      before = Corvid::PrcDeliveryAreaVersion.effective_on_date(Date.new(2024, 12, 31)).to_a
      after = Corvid::PrcDeliveryAreaVersion.effective_on_date(Date.new(2026, 1, 1)).to_a
      assert_empty before
      assert_empty after
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "another tenant's versions are invisible" do
    with_tenant(OTHER_TENANT) { record_version(program_identifier: PRG_A) }

    with_tenant(TENANT) do
      assert_equal 0, Corvid::PrcDeliveryAreaVersion.count
      assert_empty Corvid::PrcDeliveryAreaVersion.all.to_a
    end
  end

  test "versions take the current tenant when none is given on create" do
    with_tenant(TENANT) do
      assert_equal TENANT, record_version.tenant_identifier
    end
  end
end
