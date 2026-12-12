# frozen_string_literal: true

require "test_helper"

# corvid#408 (slice 1): append-only store for parsed 271 payloads (PHI-safe inspect).
class Corvid::EligibilityResponseTest < ActiveSupport::TestCase
  TENANT_A = "tnt_408"
  TENANT_B = "tnt_408_b"
  MEMBER = "mbr_408_a"
  PAYER = "pyr_408_a"
  FACILITY = "fac_408_a"
  PAYLOAD_MARKER = "SYNTH_271_MARKER_408"
  RESPONDED_AT = Time.utc(2026, 3, 15, 12, 0, 0)

  setup do
    if Corvid.const_defined?(:EligibilityResponse, false)
      Corvid::EligibilityResponse.unscoped.delete_all
    end
  end

  def sample_payload
    { "synthetic_271" => PAYLOAD_MARKER, "status" => "synthetic_active" }
  end

  def build_record(**attrs)
    Corvid::EligibilityResponse.new(
      {
        member_identifier: MEMBER,
        payer_identifier: PAYER,
        response_payload: sample_payload,
        responded_at: RESPONDED_AT,
        facility_identifier: FACILITY
      }.merge(attrs)
    )
  end

  def persist!(**attrs)
    with_tenant(TENANT_A) { build_record(**attrs).tap(&:save!) }
  end

  test "table is corvid_eligibility_responses with the pinned columns" do
    assert_equal "corvid_eligibility_responses", Corvid::EligibilityResponse.table_name
    expected = %w[
      id tenant_identifier facility_identifier member_identifier payer_identifier
      response_payload responded_at created_at updated_at
    ]
    assert_equal expected.sort, Corvid::EligibilityResponse.column_names.sort
  end

  test "queries without tenant context raise MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::EligibilityResponse.count
    end
  end

  test "a row written in tenant A is invisible from tenant B" do
    record = persist!

    with_tenant(TENANT_B) do
      assert_equal 0, Corvid::EligibilityResponse.count
      assert_nil Corvid::EligibilityResponse.find_by(id: record.id)
    end
  end

  test "member_identifier is required" do
    with_tenant(TENANT_A) do
      entry = build_record(member_identifier: nil)
      refute entry.save
      assert entry.errors[:member_identifier].any?

      entry = build_record(member_identifier: "   ")
      refute entry.save
      assert entry.errors[:member_identifier].any?
    end
  end

  test "payer_identifier is required" do
    with_tenant(TENANT_A) do
      entry = build_record(payer_identifier: nil)
      refute entry.save
      assert entry.errors[:payer_identifier].any?

      entry = build_record(payer_identifier: "")
      refute entry.save
      assert entry.errors[:payer_identifier].any?
    end
  end

  test "response_payload is required" do
    with_tenant(TENANT_A) do
      entry = build_record(response_payload: nil)
      refute entry.save
      assert entry.errors[:response_payload].any?
    end
  end

  test "responded_at is required" do
    with_tenant(TENANT_A) do
      entry = build_record(responded_at: nil)
      refute entry.save
      assert entry.errors[:responded_at].any?
    end
  end

  test "a persisted row cannot be updated" do
    with_tenant(TENANT_A) do
      entry = persist!

      assert_raises(ActiveRecord::ReadOnlyRecord) do
        entry.update!(response_payload: { "changed" => true })
      end

      assert_raises(ActiveRecord::ReadOnlyRecord) do
        entry.response_payload = { "changed" => true }
        entry.save!
      end
    end
  end

  test "a persisted row cannot be destroyed" do
    with_tenant(TENANT_A) do
      entry = persist!

      assert_raises(ActiveRecord::ReadOnlyRecord) do
        entry.destroy!
      end

      assert Corvid::EligibilityResponse.exists?(entry.id)
    end
  end

  test "inspect omits response payload values and member identifier" do
    with_tenant(TENANT_A) do
      entry = persist!
      inspected = entry.inspect

      refute_includes inspected, PAYLOAD_MARKER
      refute_includes inspected, MEMBER
    end
  end
end
