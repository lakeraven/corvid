# frozen_string_literal: true

require "test_helper"

# corvid#439: pins which guard refuses each write, so a refusal in the spec
# file cannot pass for an incidental reason.
class Corvid::CostSharingExemptionGuardTest < ActiveSupport::TestCase
  TENANT = "tnt_439_guard"
  OTHER_TENANT = "tnt_439_guard_other"

  def build_exemption(**attrs)
    Corvid::CostSharingExemption.new(
      {
        person_identifier: "pt_439_guard",
        status: "exempt",
        effective_on: Date.new(2026, 1, 1),
        evidence_reference: "evd_439_guard",
        recorded_by_identifier: "usr_439_guard",
        recorded_at: Time.utc(2026, 1, 5, 12, 0, 0)
      }.merge(attrs)
    )
  end

  test "a foreign tenant is a validation error on tenant_identifier" do
    with_tenant(TENANT) do
      row = build_exemption(tenant_identifier: OTHER_TENANT)

      refute row.valid?
      assert row.errors[:tenant_identifier].any?
    end
  end

  test "save without validation aborts in before_create for a foreign tenant" do
    with_tenant(TENANT) do
      assert_equal false, build_exemption(tenant_identifier: OTHER_TENANT).save(validate: false)
      assert_equal 0, Corvid::CostSharingExemption.unscoped.count
    end
  end

  test "save without validation stores a row whose tenant is the context's" do
    with_tenant(TENANT) do
      assert build_exemption(tenant_identifier: TENANT).save(validate: false)
      assert_equal 1, Corvid::CostSharingExemption.count
    end
  end

  test "the tenant is prefilled at build, not at save" do
    with_tenant(TENANT) do
      assert_equal TENANT, build_exemption.tenant_identifier
    end
  end

  test "save without validation and the tenant cleared fails closed in before_create" do
    with_tenant(TENANT) do
      row = build_exemption
      row.tenant_identifier = nil

      assert_equal false, row.save(validate: false)
      assert_equal 0, Corvid::CostSharingExemption.unscoped.count
    end
  end

  test "a row built under one tenant fails validation on tenant_identifier when saved under another" do
    row = with_tenant(TENANT) { build_exemption }

    with_tenant(OTHER_TENANT) do
      refute row.valid?
      assert row.errors[:tenant_identifier].any?
      assert_equal false, row.save(validate: false)
    end
    assert_equal 0, Corvid::CostSharingExemption.unscoped.count
  end

  test "persisted writes raise ReadOnlyRecord" do
    with_tenant(TENANT) do
      row = build_exemption.tap(&:save!)

      assert_raises(ActiveRecord::ReadOnlyRecord) { row.update_column(:status, "not_exempt") }
      assert_raises(ActiveRecord::ReadOnlyRecord) { row.update_columns(tenant_identifier: OTHER_TENANT) }
      assert_raises(ActiveRecord::ReadOnlyRecord) { row.update!(status: "not_exempt") }
      assert_raises(ActiveRecord::ReadOnlyRecord) { row.touch }
      assert_raises(ActiveRecord::ReadOnlyRecord) { row.destroy }
      assert_raises(ActiveRecord::ReadOnlyRecord) { row.delete }
      assert_equal "exempt", Corvid::CostSharingExemption.find(row.id).status
    end
  end

  test "an argument error never echoes the caller's value" do
    with_tenant(TENANT) do
      error = assert_raises(ArgumentError) do
        Corvid::CostSharingExemption.status_on("pt_439_guard", on: "2026-06-15")
      end
      refute_includes error.message, "2026-06-15"

      error = assert_raises(ArgumentError) do
        Corvid::PointOfCareBadge.for(:pt_439_guard_sym, facility: "fac_439_guard", on: Date.new(2026, 6, 15))
      end
      refute_includes error.message, "pt_439_guard_sym"
    end
  end

  test "the badge's could-not-determine code is TribalEligibilityService's fail-closed reason" do
    assert_includes Corvid::TribalEligibilityService::HARD_FAIL_REASONS.map(&:to_s),
                    Corvid::PointOfCareBadge::COULD_NOT_DETERMINE_REASON
  end

  test "a facility with surrounding whitespace is refused without echoing it" do
    with_tenant(TENANT) do
      error = assert_raises(ArgumentError) do
        Corvid::PointOfCareBadge.for("pt_439_guard", facility: " fac_439_guard_ws", on: Date.new(2026, 6, 15))
      end
      refute_includes error.message, "fac_439_guard_ws"
    end
  end

  test "the guards name the refusing rule for out-of-bounds recorded_at and inexact identifiers" do
    with_tenant(TENANT) do
      travel_to(Time.utc(2026, 6, 1, 9, 0, 0)) do
        row = build_exemption(recorded_at: Time.utc(2026, 6, 1, 9, 5, 1))
        refute row.valid?
        assert_includes row.errors[:recorded_at], "cannot be in the future"
      end

      row = build_exemption(recorded_at: Time.utc(1999, 12, 31, 23, 59, 59))
      refute row.valid?
      assert_includes row.errors[:recorded_at], "cannot be before 2000-01-01 UTC"

      row = build_exemption(person_identifier: :pt_439_guard)
      refute row.valid?
      assert_includes row.errors[:person_identifier], "must be a non-blank String with no surrounding whitespace"
    end
  end

  test "a row read back from the database keeps valid exact identifiers" do
    with_tenant(TENANT) do
      id = build_exemption.tap(&:save!).id

      assert Corvid::CostSharingExemption.find(id).valid?
    end
  end

  test "effective dates outside 2000-01-01..9999-12-31 are refused by the range validation" do
    with_tenant(TENANT) do
      row = build_exemption(effective_on: Date.new(1999, 12, 31))
      refute row.valid?
      assert_includes row.errors[:effective_on], "must be within 2000-01-01..9999-12-31"

      row = build_exemption(effective_through: Date.new(10_000, 1, 1))
      refute row.valid?
      assert_includes row.errors[:effective_through], "must be within 2000-01-01..9999-12-31"
    end
  end

  test "an on outside the lookup range is refused with a fixed message" do
    with_tenant(TENANT) do
      error = assert_raises(ArgumentError) do
        Corvid::CostSharingExemption.status_on("pt_439_guard", on: Date.new(10_000, 1, 1))
      end
      assert_equal "on must be within 0001-01-01..9999-12-31", error.message
    end
  end

  test "supersession is by entry order, not recorded_at" do
    with_tenant(TENANT) do
      build_exemption(status: "not_exempt", recorded_at: Time.utc(2026, 6, 1, 12, 0, 0)).save!
      build_exemption(status: "exempt", recorded_at: Time.utc(2026, 1, 2, 12, 0, 0)).save!

      assert_equal "exempt", Corvid::CostSharingExemption.status_on("pt_439_guard", on: Date.new(2026, 6, 15)).value
    end
  end

  test "a DateTime is refused as on" do
    with_tenant(TENANT) do
      assert_raises(ArgumentError) do
        Corvid::CostSharingExemption.status_on("pt_439_guard", on: DateTime.new(2026, 6, 15))
      end
      assert_raises(ArgumentError) do
        Corvid::PointOfCareBadge.for("pt_439_guard", facility: "fac_439_guard", on: DateTime.new(2026, 6, 15))
      end
    end
  end

  test "a caller-assigned id is refused by the id rule alone, with or without validation" do
    with_tenant(TENANT) do
      row = build_exemption(id: 9_000_000_000_001)

      refute row.valid?
      assert_equal [ :id ], row.errors.attribute_names
      assert_includes row.errors[:id], "is assigned by the database and cannot be set"
      assert_equal false, row.save(validate: false)
      assert_equal 0, Corvid::CostSharingExemption.unscoped.count
    end
  end

  test "a blank tenant context is a validation error on tenant_identifier alone" do
    with_tenant(" ") do
      row = build_exemption(tenant_identifier: " ")

      refute row.valid?
      assert_equal [ :tenant_identifier ], row.errors.attribute_names
    end
  end

  test "the badge's hard-fail codes are TribalEligibilityService's, as strings" do
    assert_equal Corvid::TribalEligibilityService::HARD_FAIL_REASONS.map(&:to_s),
                 Corvid::PointOfCareBadge::HARD_FAIL_REASONS
  end
end
