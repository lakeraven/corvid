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

  def expires_on_in_database(version_id)
    Corvid::PrcDeliveryAreaVersion.unscoped.where(id: version_id).pick(:expires_on)
  end

  def county_fips_codes_in_database(version_id)
    Corvid::PrcDeliveryAreaVersion.unscoped.where(id: version_id).pick(:county_fips_codes)
  end

  def updated_at_in_database(version_id)
    Corvid::PrcDeliveryAreaVersion.unscoped.where(id: version_id).pick(:updated_at)
  end

  def prc_delivery_area_subclass
    Class.new(Corvid::PrcDeliveryAreaVersion) do
      def self.name = "Corvid::PrcDeliveryAreaVersionSubclass414"
    end
  end

  def assert_without_tenant_context
    Corvid::TenantContext.reset!
    yield
  ensure
    Corvid::TenantContext.reset!
  end

  def refused_or_missing_tenant_context?
    result = yield
    result == false
  rescue Corvid::MissingTenantContextError, ActiveRecord::ActiveRecordError
    true
  end

  def assert_bypass_write_refused(version, expected_expires_on:, &block)
    id = version.id
    assert_stored_expires_on(expected_expires_on, id)

    assert_raises(ActiveRecord::ActiveRecordError, &block)

    assert_stored_expires_on(expected_expires_on, id)
  end

  # assert_equal refuses a nil expectation; an open version expects nil.
  def assert_stored_expires_on(expected, id)
    if expected.nil?
      assert_nil expires_on_in_database(id)
    else
      assert_equal expected, expires_on_in_database(id)
    end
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

  # -- round 1 review findings ----------------------------------------------

  test "immutability holds on validation-skipping paths that still run callbacks" do
    with_tenant(TENANT) do
      version = record_version(county_fips_codes: %w[99001], basis_citation: BASIS_CFR)

      assert refused? { version.update_attribute(:county_fips_codes, %w[99009]) }
      assert refused? { version.update_attribute(:basis_citation, "rewritten") }

      version.effective_on = Date.new(2020, 1, 1)
      assert refused? { version.save(validate: false) }

      version.reload
      version.county_fips_codes << "99009"
      assert refused? { version.save(validate: false) }

      fresh = Corvid::PrcDeliveryAreaVersion.find(version.id)
      assert_equal %w[99001], fresh.county_fips_codes
      assert_equal BASIS_CFR, fresh.basis_citation
      assert_equal Date.new(2025, 1, 1), fresh.effective_on
    end
  end

  test "closed versions refuse expires_on changes via update_attribute including reopening" do
    with_tenant(TENANT) do
      version = record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )

      assert refused? { version.update_attribute(:expires_on, nil) }
      assert refused? { version.update_attribute(:expires_on, Date.new(2026, 6, 30)) }
      assert_equal Date.new(2025, 12, 31), Corvid::PrcDeliveryAreaVersion.find(version.id).expires_on
    end
  end

  test "an open version may close via update_attribute on expires_on" do
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      assert version.update_attribute(:expires_on, Date.new(2025, 12, 31))
      assert_equal Date.new(2025, 12, 31), Corvid::PrcDeliveryAreaVersion.find(version.id).expires_on
    end
  end

  test "invalid calendar dates on create are refused without silent nil coercion" do
    with_tenant(TENANT) do
      version = build_version(expires_on: "2025-13-45")
      refute version.save
      assert version.errors[:expires_on].any?
      assert_equal 0, Corvid::PrcDeliveryAreaVersion.count

      version = build_version(effective_on: "2025-02-30")
      refute version.save
      assert version.errors[:effective_on].any?
    end
  end

  test "closing with invalid expires_on values is refused and leaves expires_on unset" do
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)

      refute version.update(expires_on: "2025-13-45")
      assert version.errors[:expires_on].any?
      assert_nil version.reload.expires_on

      refute version.update(expires_on: 20_251_231)
      assert version.errors[:expires_on].any?

      dt_version = build_version(expires_on: DateTime.new(2025, 12, 31))
      refute dt_version.save
      assert dt_version.errors[:expires_on].any?

      time_version = build_version(expires_on: Time.utc(2025, 12, 31))
      refute time_version.save
      assert time_version.errors[:expires_on].any?
    end
  end

  test "an ISO date string for expires_on is accepted and stored as a Date" do
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: "2025-12-31")
      assert_equal Date.new(2025, 12, 31), version.reload.expires_on
    end
  end

  test "closing is once only even from stale handles" do
    with_tenant(TENANT) do
      id = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil).id
      a = Corvid::PrcDeliveryAreaVersion.find(id)
      b = Corvid::PrcDeliveryAreaVersion.find(id)

      assert a.update(expires_on: Date.new(2025, 6, 30))
      assert refused? { b.update(expires_on: Date.new(2025, 3, 31)) }
      assert_equal Date.new(2025, 6, 30), Corvid::PrcDeliveryAreaVersion.find(id).expires_on
    end
  end

  test "a version cannot be written into another tenant" do
    with_tenant(TENANT) do
      version = build_version(tenant_identifier: OTHER_TENANT)
      refute version.save
      assert version.errors[:tenant_identifier].any?
    end
    with_tenant(OTHER_TENANT) do
      assert_equal 0, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  test "the database rejects county elements containing a comma or invalid fips lengths" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::PrcDeliveryAreaVersion.insert_all([ raw_row(county_fips_codes: [ "99001,99002" ]) ])
      end
      assert_db_rejects do
        Corvid::PrcDeliveryAreaVersion.insert_all([ raw_row(county_fips_codes: %w[9900 990011]) ])
      end
      assert_equal 0, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  # -- round 2 review findings --

  test "a first close combined with another change is refused on the validation-skipping path" do
    with_tenant(TENANT) do
      version = record_version(county_fips_codes: %w[99001], basis_citation: BASIS_CFR)

      version.expires_on = Date.new(2025, 12, 31)
      version.county_fips_codes = %w[99009]
      refute version.save(validate: false)

      fresh = Corvid::PrcDeliveryAreaVersion.find(version.id)
      assert_nil fresh.expires_on
      assert_equal %w[99001], fresh.county_fips_codes

      version.reload
      version.expires_on = Date.new(2025, 12, 31)
      version.basis_citation = "rewritten alongside close"
      refute version.save(validate: false)

      fresh = Corvid::PrcDeliveryAreaVersion.find(version.id)
      assert_nil fresh.expires_on
      assert_equal BASIS_CFR, fresh.basis_citation

      version.reload
      version.expires_on = Date.new(2025, 12, 31)
      version.effective_on = Date.new(2024, 6, 1)
      refute version.save(validate: false)

      fresh = Corvid::PrcDeliveryAreaVersion.find(version.id)
      assert_nil fresh.expires_on
      assert_equal Date.new(2025, 1, 1), fresh.effective_on
    end
  end

  test "a close with a non-calendar expires_on is refused on the callback path" do
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      id = version.id

      assert refused? { version.update_attribute(:expires_on, "2026-3-4") }
      assert_nil Corvid::PrcDeliveryAreaVersion.find(id).expires_on

      version.reload
      assert refused? { version.update_attribute(:expires_on, DateTime.new(2025, 12, 31)) }
      assert_nil Corvid::PrcDeliveryAreaVersion.find(id).expires_on

      version.reload
      assert refused? { version.update_attribute(:expires_on, "20251231") }
      assert_nil Corvid::PrcDeliveryAreaVersion.find(id).expires_on
    end
  end

  # -- callback-bypass immutability (issue #414 thread fixes) ---------------

  test "callback bypass on a closed version refuses expires_on changes and plain touch" do
    with_tenant(TENANT) do
      version = record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )
      expected = Date.new(2025, 12, 31)

      assert_bypass_write_refused(version, expected_expires_on: expected) do
        version.touch
      end

      assert_bypass_write_refused(version, expected_expires_on: expected) do
        version.touch(:expires_on, time: Time.utc(2026, 6, 30))
      end

      assert_bypass_write_refused(version, expected_expires_on: expected) do
        version.update_column(:expires_on, Date.new(2027, 1, 1))
      end

      assert_bypass_write_refused(version, expected_expires_on: expected) do
        version.update_columns(expires_on: Date.new(2027, 1, 1))
      end
    end
  end

  test "callback bypass on an open version refuses closing via update_column paths" do
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)

      assert_bypass_write_refused(version, expected_expires_on: nil) do
        version.update_column(:expires_on, Date.new(2025, 12, 31))
      end

      assert_bypass_write_refused(version, expected_expires_on: nil) do
        version.update_columns(expires_on: Date.new(2025, 12, 31))
      end

      assert_bypass_write_refused(version, expected_expires_on: nil) do
        version.touch
      end
    end
  end

  test "scoped and unscoped relation update_all refuse expires_on changes" do
    with_tenant(TENANT) do
      closed = record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )
      open_version = record_version(
        effective_on: Date.new(2026, 1, 1),
        expires_on: nil,
        county_fips_codes: %w[99003]
      )

      [ [ closed, Date.new(2025, 12, 31) ], [ open_version, nil ] ].each do |version, expected|
        id = version.id

        assert_bypass_write_refused(version, expected_expires_on: expected) do
          Corvid::PrcDeliveryAreaVersion.where(id: id).update_all(expires_on: Date.new(2027, 1, 1))
        end

        assert_bypass_write_refused(version, expected_expires_on: expected) do
          Corvid::PrcDeliveryAreaVersion.unscoped.where(id: id).update_all(expires_on: Date.new(2027, 1, 1))
        end
      end
    end
  end

  test "class update_all refuses expires_on changes on a closed version" do
    with_tenant(TENANT) do
      version = record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )

      assert_bypass_write_refused(version, expected_expires_on: Date.new(2025, 12, 31)) do
        Corvid::PrcDeliveryAreaVersion.update_all(expires_on: Date.new(2027, 1, 1))
      end
    end
  end

  test "class update_all refuses closing an open version" do
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)

      assert_bypass_write_refused(version, expected_expires_on: nil) do
        Corvid::PrcDeliveryAreaVersion.update_all(expires_on: Date.new(2025, 12, 31))
      end
    end
  end

  test "upsert on existing id refuses overwriting expires_on" do
    with_tenant(TENANT) do
      version = record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )
      expected = Date.new(2025, 12, 31)
      row = Corvid::PrcDeliveryAreaVersion.unscoped.find(version.id).attributes
      row["expires_on"] = Date.new(2027, 1, 1)

      assert_bypass_write_refused(version, expected_expires_on: expected) do
        Corvid::PrcDeliveryAreaVersion.upsert_all([ row ], unique_by: :id)
      end

      assert_bypass_write_refused(version, expected_expires_on: expected) do
        Corvid::PrcDeliveryAreaVersion.upsert(
          row,
          unique_by: :id,
          update_only: %i[expires_on]
        )
      end
    end
  end

  test "the supported first-close path via update! still works when bypass paths are guarded" do
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      version.update!(expires_on: Date.new(2025, 12, 31))
      assert_equal Date.new(2025, 12, 31), expires_on_in_database(version.id)
    end
  end

  test "a new version starting on an existing version's expires_on day overlaps and is refused" do
    with_tenant(TENANT) do
      record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )

      on_expiry_day = build_version(
        effective_on: Date.new(2025, 12, 31),
        expires_on: nil,
        county_fips_codes: %w[99003]
      )
      refute on_expiry_day.save
      assert on_expiry_day.errors.any?
      assert_equal 1, Corvid::PrcDeliveryAreaVersion.count

      day_after = build_version(
        effective_on: Date.new(2026, 1, 1),
        expires_on: nil,
        county_fips_codes: %w[99003]
      )
      assert day_after.save, day_after.errors.full_messages.inspect
      assert_equal 2, Corvid::PrcDeliveryAreaVersion.count
    end
  end

  # -- round 2 spec seat (issue #414) ---------------------------------------

  test "cross-tenant unscoped update cannot close another tenant open version" do
    version_id = nil
    with_tenant(TENANT) do
      version_id = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil).id
    end

    with_tenant(OTHER_TENANT) do
      foreign = Corvid::PrcDeliveryAreaVersion.unscoped.find(version_id)
      refute foreign.update(expires_on: Date.new(2025, 12, 31))
    end

    assert_nil expires_on_in_database(version_id)

    with_tenant(TENANT) do
      assert_nil Corvid::PrcDeliveryAreaVersion.find(version_id).expires_on
    end
  end

  test "cross-tenant unscoped update! cannot close another tenant open version" do
    version_id = nil
    with_tenant(TENANT) do
      version_id = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil).id
    end

    with_tenant(OTHER_TENANT) do
      foreign = Corvid::PrcDeliveryAreaVersion.unscoped.find(version_id)
      assert_raises(ActiveRecord::ActiveRecordError) do
        foreign.update!(expires_on: Date.new(2025, 12, 31))
      end
    end

    assert_nil expires_on_in_database(version_id)
  end

  test "update without tenant context is refused and leaves the row unchanged" do
    loaded = nil
    version_id = nil
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      version_id = version.id
      loaded = Corvid::PrcDeliveryAreaVersion.find(version_id)
    end

    assert_without_tenant_context do
      assert(refused_or_missing_tenant_context? do
        loaded.update(expires_on: Date.new(2025, 12, 31))
      end)
      assert_nil expires_on_in_database(version_id)
    end
  end

  test "save without tenant context on a loaded version is refused and leaves the row unchanged" do
    loaded = nil
    version_id = nil
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      version_id = version.id
      loaded = Corvid::PrcDeliveryAreaVersion.find(version_id)
    end

    assert_without_tenant_context do
      assert refused_or_missing_tenant_context? { loaded.save }
      assert_nil expires_on_in_database(version_id)
    end
  end

  test "subclass scoped relation update_all cannot change county_fips_codes" do
    with_tenant(TENANT) do
      version = record_version(county_fips_codes: %w[99001 99002])
      klass = prc_delivery_area_subclass
      expected = %w[99001 99002]
      id = version.id

      assert_equal expected, county_fips_codes_in_database(id)

      assert_raises(ActiveRecord::ActiveRecordError) do
        klass.where(id: id).update_all(county_fips_codes: %w[99009])
      end

      assert_equal expected, county_fips_codes_in_database(id)
    end
  end

  test "subclass unscoped relation update_all cannot change county_fips_codes" do
    with_tenant(TENANT) do
      version = record_version(county_fips_codes: %w[99001 99002])
      klass = prc_delivery_area_subclass
      expected = %w[99001 99002]
      id = version.id

      assert_equal expected, county_fips_codes_in_database(id)

      assert_raises(ActiveRecord::ActiveRecordError) do
        klass.unscoped.where(id: id).update_all(county_fips_codes: %w[99009])
      end

      assert_equal expected, county_fips_codes_in_database(id)
    end
  end

  test "subclass instance touch and update_column cannot change county_fips_codes" do
    with_tenant(TENANT) do
      version = record_version(county_fips_codes: %w[99001 99002])
      klass = prc_delivery_area_subclass
      instance = klass.find(version.id)
      expected = %w[99001 99002]
      id = version.id

      assert_raises(ActiveRecord::ActiveRecordError) { instance.touch }
      assert_equal expected, county_fips_codes_in_database(id)

      assert_raises(ActiveRecord::ActiveRecordError) do
        instance.update_column(:county_fips_codes, %w[99009])
      end

      assert_equal expected, county_fips_codes_in_database(id)
    end
  end

  test "instance delete is refused and leaves the row" do
    with_tenant(TENANT) do
      version = record_version
      id = version.id

      assert_raises(ActiveRecord::ActiveRecordError) { version.delete }

      assert Corvid::PrcDeliveryAreaVersion.exists?(id)
    end
  end

  test "save on an unchanged open version returns true without errors or row changes" do
    with_tenant(TENANT) do
      version = record_version(effective_on: Date.new(2025, 1, 1), expires_on: nil)
      version.reload
      id = version.id
      updated_at_before = updated_at_in_database(id)

      assert version.save, version.errors.full_messages.inspect
      assert_empty version.errors
      assert_nil expires_on_in_database(id)
      assert_equal updated_at_before, updated_at_in_database(id)
    end
  end

  test "save on an unchanged closed version returns true without errors or row changes" do
    with_tenant(TENANT) do
      version = record_version(
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31)
      )
      version.reload
      id = version.id
      updated_at_before = updated_at_in_database(id)

      assert version.save, version.errors.full_messages.inspect
      assert_empty version.errors
      assert_equal Date.new(2025, 12, 31), expires_on_in_database(id)
      assert_equal updated_at_before, updated_at_in_database(id)
    end
  end

  test "insert_all under tenant scope stores the current tenant not the row hash tenant_identifier" do
    with_tenant(TENANT) do
      Corvid::PrcDeliveryAreaVersion.insert_all([ raw_row(tenant_identifier: OTHER_TENANT) ])
    end

    with_tenant(TENANT) do
      assert_equal 1, Corvid::PrcDeliveryAreaVersion.count
      assert_equal TENANT, Corvid::PrcDeliveryAreaVersion.first.tenant_identifier
    end

    with_tenant(OTHER_TENANT) do
      assert_equal 0, Corvid::PrcDeliveryAreaVersion.count
    end
  end
end
