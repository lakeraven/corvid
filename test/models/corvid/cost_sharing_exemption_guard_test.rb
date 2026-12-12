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

  test "save without validation and no tenant set fails closed" do
    with_tenant(TENANT) do
      assert_equal false, build_exemption.save(validate: false)
      assert_equal 0, Corvid::CostSharingExemption.unscoped.count
    end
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

  test "bulk insert through the model is refused by the NOT NULL tenant" do
    with_tenant(TENANT) do
      row = build_exemption.attributes.except("id", "tenant_identifier", "created_at", "updated_at")

      assert_raises(ActiveRecord::NotNullViolation) do
        ActiveRecord::Base.transaction(requires_new: true) { Corvid::CostSharingExemption.insert_all([ row ]) }
      end
      assert_equal 0, Corvid::CostSharingExemption.unscoped.count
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
end
