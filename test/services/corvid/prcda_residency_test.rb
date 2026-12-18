# frozen_string_literal: true

require "test_helper"

# corvid#414 (slice 1): PRC delivery area residency evaluation (county FIPS + date).
class Corvid::PrcdaResidencyTest < ActiveSupport::TestCase
  TENANT = "tnt_414"
  OTHER_TENANT = "tnt_414_other"
  PRG_A = "prg_414_a"
  STAFF = "staff_414_1"

  BASIS_A = "synthetic version A citation"
  BASIS_B = "synthetic version B citation"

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
        basis_citation: BASIS_A,
        effective_on: Date.new(2025, 1, 1),
        expires_on: Date.new(2025, 12, 31),
        county_fips_codes: %w[99001 99002],
        recorded_by_identifier: STAFF
      }.merge(attrs)
    )
  end

  def record_version(**attrs)
    build_version(**attrs).tap(&:save!)
  end

  def evaluate(**kwargs)
    defaults = {
      program_identifier: PRG_A,
      county_fips: "99001",
      date_of_service: Date.new(2025, 6, 30)
    }
    Corvid::PrcdaResidency.evaluate(**defaults.merge(kwargs))
  end

  def seed_point_in_time_versions!
    record_version(
      basis_citation: BASIS_A,
      county_fips_codes: %w[99001 99002],
      effective_on: Date.new(2025, 1, 1),
      expires_on: Date.new(2025, 12, 31)
    )
    record_version(
      basis_citation: BASIS_B,
      county_fips_codes: %w[99002 99003],
      effective_on: Date.new(2026, 1, 1),
      expires_on: nil
    )
  end

  def raw_version_row(overrides = {})
    now = Time.current
    {
      tenant_identifier: TENANT,
      program_identifier: PRG_A,
      basis_kind: "cfr_136_22",
      basis_citation: "raw overlapping citation",
      effective_on: Date.new(2025, 1, 1),
      expires_on: Date.new(2025, 12, 31),
      county_fips_codes: %w[99001],
      recorded_by_identifier: STAFF,
      created_at: now,
      updated_at: now
    }.merge(overrides)
  end

  # -- constants ------------------------------------------------------------

  test "statuses are exactly in out and could_not_determine" do
    assert_equal %i[in out could_not_determine], Corvid::PrcdaResidency::STATUSES
  end

  test "undetermined reasons are pinned" do
    expected = %i[
      missing_program missing_county unmapped_county missing_date
      no_effective_version ambiguous_versions
    ]
    assert_equal expected, Corvid::PrcdaResidency::UNDETERMINED_REASONS
  end

  test "evaluate without tenant context raises" do
    assert_raises(Corvid::MissingTenantContextError) do
      evaluate(county_fips: "99001", date_of_service: Date.new(2025, 6, 30))
    end
  end

  test "invalid inputs without tenant context raise instead of short-circuiting to could_not_determine" do
    Corvid::TenantContext.reset!

    [
      -> { evaluate(program_identifier: nil) },
      -> { evaluate(program_identifier: "   ") },
      -> { evaluate(county_fips: nil) },
      -> { evaluate(county_fips: "   ") },
      -> { evaluate(county_fips: "123") },
      -> { evaluate(date_of_service: nil) },
      -> { evaluate(date_of_service: "2025-06-30") },
      -> { evaluate(date_of_service: Time.utc(2025, 6, 30)) }
    ].each do |call|
      assert_raises(Corvid::MissingTenantContextError, &call)
    end
  ensure
    Corvid::TenantContext.reset!
  end

  # -- determined outcomes --------------------------------------------------

  test "returns in when exactly one effective version includes the county" do
    with_tenant(TENANT) do
      version = record_version
      result = evaluate(county_fips: "99001", date_of_service: Date.new(2025, 6, 30))

      assert result.in?
      refute result.out?
      refute result.could_not_determine?
      assert result.determined?
      assert_equal :in, result.status
      assert_nil result.reason
      assert_equal version.id, result.version_id
      assert_equal BASIS_A, result.basis_citation
      assert_equal Date.new(2025, 1, 1), result.effective_on
      assert_equal Date.new(2025, 12, 31), result.expires_on
    end
  end

  test "returns out when exactly one effective version excludes a well-formed county" do
    with_tenant(TENANT) do
      version = record_version
      result = evaluate(county_fips: "99003", date_of_service: Date.new(2025, 6, 30))

      assert result.out?
      refute result.in?
      assert result.determined?
      assert_equal :out, result.status
      assert_nil result.reason
      assert_equal version.id, result.version_id
    end
  end

  # -- could_not_determine inputs -------------------------------------------

  test "missing program identifier yields missing_program" do
    with_tenant(TENANT) do
      record_version
      result = evaluate(program_identifier: nil)
      assert result.could_not_determine?
      assert_equal :could_not_determine, result.status
      assert_equal :missing_program, result.reason
      assert_nil result.version_id
    end
  end

  test "blank program identifier yields missing_program" do
    with_tenant(TENANT) do
      result = evaluate(program_identifier: "   ")
      assert_equal :missing_program, result.reason
    end
  end

  test "missing county yields missing_county" do
    with_tenant(TENANT) do
      record_version
      [ nil, "", "   " ].each do |missing|
        result = evaluate(county_fips: missing)
        assert result.could_not_determine?
        assert_equal :missing_county, result.reason, "county #{missing.inspect} should be missing_county"
        assert_nil result.version_id
      end
    end
  end

  test "with program present missing county outranks missing date" do
    with_tenant(TENANT) do
      record_version
      result = evaluate(county_fips: nil, date_of_service: nil)
      assert_equal :missing_county, result.reason
      assert_nil result.version_id
    end
  end

  test "malformed county fips yields unmapped_county without coercion" do
    with_tenant(TENANT) do
      record_version
      [ "9901", "99001x", 99_001, " 99001 " ].each do |bad|
        result = evaluate(county_fips: bad)
        assert_equal :unmapped_county, result.reason, "county #{bad.inspect} should be unmapped"
        assert result.could_not_determine?
      end
    end
  end

  test "missing or non-Date date_of_service yields missing_date" do
    with_tenant(TENANT) do
      record_version
      [ nil, "2025-06-30", Time.utc(2025, 6, 30), DateTime.new(2025, 6, 30), 20_250_630 ].each do |bad|
        result = evaluate(date_of_service: bad)
        assert_equal :missing_date, result.reason, "date #{bad.inspect} should be missing_date"
      end
    end
  end

  test "when program county and date are all missing program reason wins" do
    with_tenant(TENANT) do
      result = evaluate(program_identifier: nil, county_fips: nil, date_of_service: nil)
      assert_equal :missing_program, result.reason
    end
  end

  test "could_not_determine results are never in or out" do
    with_tenant(TENANT) do
      record_version
      [
        evaluate(county_fips: nil),
        evaluate(county_fips: "9901"),
        evaluate(date_of_service: nil),
        evaluate(date_of_service: Date.new(2024, 12, 31))
      ].each do |result|
        assert result.could_not_determine?, "expected undetermined, got #{result.status} (#{result.reason})"
        refute result.in?
        refute result.out?
      end

      out_result = evaluate(county_fips: "99003", date_of_service: Date.new(2025, 6, 30))
      assert out_result.out?
      refute out_result.in?

      Corvid::PrcDeliveryAreaVersion.unscoped.delete_all if defined?(Corvid::PrcDeliveryAreaVersion)
      bare = evaluate
      assert_equal :no_effective_version, bare.reason
      refute bare.in?
      refute bare.out?
    end
  end

  # -- no effective version -------------------------------------------------

  test "no version effective on date yields no_effective_version" do
    with_tenant(TENANT) do
      record_version(effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 12, 31))
      before = evaluate(date_of_service: Date.new(2024, 12, 31))
      after = evaluate(date_of_service: Date.new(2026, 6, 1))

      assert_equal :no_effective_version, before.reason
      assert_equal :no_effective_version, after.reason
      assert_nil before.version_id
    end
  end

  test "a gap between versions yields no_effective_version" do
    with_tenant(TENANT) do
      record_version(effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 6, 30))
      record_version(
        effective_on: Date.new(2025, 10, 1),
        expires_on: Date.new(2025, 12, 31),
        county_fips_codes: %w[99002]
      )
      result = evaluate(date_of_service: Date.new(2025, 8, 15))
      assert_equal :no_effective_version, result.reason
    end
  end

  test "another program's version does not satisfy evaluation" do
    with_tenant(TENANT) do
      record_version(program_identifier: "prg_414_other", county_fips_codes: %w[99001])
      result = evaluate(program_identifier: PRG_A, county_fips: "99001")
      assert_equal :no_effective_version, result.reason
    end
  end

  test "tenant with no versions yields no_effective_version" do
    with_tenant(TENANT) do
      result = evaluate
      assert_equal :no_effective_version, result.reason
    end
  end

  # -- ambiguous versions ---------------------------------------------------

  test "more than one effective version yields ambiguous_versions" do
    with_tenant(TENANT) do
      Corvid::PrcDeliveryAreaVersion.insert_all(
        [
          raw_version_row(effective_on: Date.new(2025, 1, 1), expires_on: Date.new(2025, 12, 31)),
          raw_version_row(
            basis_citation: "second overlapping citation",
            effective_on: Date.new(2025, 6, 1),
            expires_on: Date.new(2026, 6, 30),
            county_fips_codes: %w[99002]
          )
        ]
      )
      result = evaluate(date_of_service: Date.new(2025, 7, 1))
      assert_equal :ambiguous_versions, result.reason
      assert result.could_not_determine?
      refute result.determined?
    end
  end

  # -- point in time --------------------------------------------------------

  test "county 99001 is in on 2025-06-30 and out on 2026-06-30" do
    with_tenant(TENANT) do
      seed_point_in_time_versions!
      in_2025 = evaluate(county_fips: "99001", date_of_service: Date.new(2025, 6, 30))
      out_2026 = evaluate(county_fips: "99001", date_of_service: Date.new(2026, 6, 30))

      assert in_2025.in?
      assert out_2026.out?
      assert_equal BASIS_A, in_2025.basis_citation
      assert_equal BASIS_B, out_2026.basis_citation
    end
  end

  test "county 99003 is out on 2025-06-30 and in on 2026-06-30" do
    with_tenant(TENANT) do
      seed_point_in_time_versions!
      out_2025 = evaluate(county_fips: "99003", date_of_service: Date.new(2025, 6, 30))
      in_2026 = evaluate(county_fips: "99003", date_of_service: Date.new(2026, 6, 30))

      assert out_2025.out?
      assert in_2026.in?
    end
  end

  test "boundary days 2025-12-31 and 2026-01-01 resolve to versions A and B" do
    with_tenant(TENANT) do
      seed_point_in_time_versions!
      last_a = evaluate(county_fips: "99001", date_of_service: Date.new(2025, 12, 31))
      first_b = evaluate(county_fips: "99003", date_of_service: Date.new(2026, 1, 1))

      assert last_a.in?
      assert_equal BASIS_A, last_a.basis_citation
      assert first_b.in?
      assert_equal BASIS_B, first_b.basis_citation
    end
  end

  test "a date before the first version is no_effective_version" do
    with_tenant(TENANT) do
      seed_point_in_time_versions!
      result = evaluate(date_of_service: Date.new(2024, 12, 31))
      assert_equal :no_effective_version, result.reason
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "a version under another tenant never makes a county in or out" do
    with_tenant(OTHER_TENANT) do
      record_version(county_fips_codes: %w[99001 99002 99003], expires_on: nil)
    end

    with_tenant(TENANT) do
      result = evaluate(county_fips: "99001", date_of_service: Date.new(2025, 6, 30))
      assert_equal :no_effective_version, result.reason
      refute result.determined?
    end
  end

  # -- read-only evaluation -------------------------------------------------

  test "evaluate does not write to the database" do
    with_tenant(TENANT) do
      record_version
      counts = lambda do
        [
          Corvid::PrcDeliveryAreaVersion.count,
          Corvid::PrcDeliveryAreaVersion.unscoped.count
        ]
      end
      before = counts.call
      evaluate
      evaluate(county_fips: "99003", date_of_service: Date.new(2025, 9, 1))
      assert_equal before, counts.call
    end
  end

  test "result is a PrcdaResidency::Result" do
    with_tenant(TENANT) do
      record_version
      result = evaluate
      assert_instance_of Corvid::PrcdaResidency::Result, result
    end
  end

  # -- round 2 review findings --

  test "a non-String program identifier never matches a stored version" do
    with_tenant(TENANT) do
      record_version

      symbol_result = evaluate(program_identifier: :prg_414_a)
      assert symbol_result.could_not_determine?
      assert_equal :missing_program, symbol_result.reason

      integer_result = evaluate(program_identifier: 414)
      assert integer_result.could_not_determine?
      assert_equal :missing_program, integer_result.reason
    end
  end
end
