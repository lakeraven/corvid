# frozen_string_literal: true

require "test_helper"

# corvid#408 (slice 1): model regressions for cross-tenant creates, future
# responded_at, vault-token shape, and append-only bypasses.
class Corvid::EligibilityResponseHardeningTest < ActiveSupport::TestCase
  TENANT_A = "tnt_408"
  TENANT_B = "tnt_408_b"
  MEMBER = "mbr_408_a"
  OTHER_MEMBER = "mbr_408_b"
  PAYER = "pyr_408_a"
  FACILITY = "fac_408_a"
  RESPONSE_TOKEN = "rsp_408_a"
  RESPONDED_AT = Time.utc(2026, 3, 15, 12, 0, 0)

  setup do
    if Corvid.const_defined?(:EligibilityResponse, false)
      Corvid::EligibilityResponse.unscoped.delete_all
    end
  end

  test "create cannot write a row for a different tenant" do
    travel_to(RESPONDED_AT) do
      foreign = nil
      assert_raises(ActiveRecord::RecordInvalid) do
        with_tenant(TENANT_A) do
          foreign = build_record(tenant_identifier: TENANT_B)
          foreign.save!
        end
      end
      assert foreign.errors[:tenant_identifier].any?,
        "a different tenant_identifier must be rejected on create"
      assert_empty foreign.errors[:responded_at]
    end

    assert_equal 0, Corvid::EligibilityResponse.unscoped.count
    assert_equal 0, with_tenant(TENANT_B) { Corvid::EligibilityResponse.count }
  end

  test "create without a tenant context fails and writes nothing" do
    travel_to(RESPONDED_AT) do
      assert_raises(Corvid::MissingTenantContextError) do
        build_record.save!
      end

      assert_raises(
        Corvid::MissingTenantContextError,
        "an explicit tenant with no current tenant must be rejected"
      ) do
        build_record(tenant_identifier: TENANT_B).save!
      end
    end

    assert_equal 0, with_tenant(TENANT_A) { Corvid::EligibilityResponse.count }
    assert_equal 0, with_tenant(TENANT_B) { Corvid::EligibilityResponse.count }
  end

  test "create in the current tenant stores that tenant" do
    travel_to(RESPONDED_AT) do
      stamped = with_tenant(TENANT_A) { build_record.tap(&:save!) }
      assert_equal TENANT_A, stamped.tenant_identifier

      named = with_tenant(TENANT_A) do
        build_record(tenant_identifier: TENANT_A, member_identifier: OTHER_MEMBER).tap(&:save!)
      end
      assert_equal TENANT_A, named.tenant_identifier
    end
  end

  test "responded_at after the current time is not saved" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        entry = build_record(responded_at: Time.current + 1.second)

        refute entry.save
        assert entry.errors[:responded_at].any?
        refute entry.persisted?
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "responded_at equal to the current time is saved" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        entry = build_record(responded_at: Time.current)

        assert entry.save, entry.errors.full_messages.inspect
        assert_equal Time.current, entry.responded_at
      end
    end
  end

  test "response_token must be a 1..255 character vault token" do
    rejected = [
      " rsp_408_a",
      "rsp_408_a ",
      "rsp 408",
      "rsp*408",
      "rsp~408",
      "rsp^408",
      "_rsp",
      ".rsp",
      "-rsp",
      ":rsp",
      "a" * 256,
      ("a" * 254) + "*",
      "ISA*00*SYNTH"
    ]

    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        rejected.each do |token|
          entry = build_record(response_token: token)
          refute entry.save, "expected #{token.inspect} to be rejected"
          assert entry.errors[:response_token].any?, token.inspect
          refute entry.persisted?
        end
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "response_token must be a String rather than a value that casts to one" do
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        entry = build_record(response_token: 123)

        refute entry.save
        assert entry.errors[:response_token].any?
        assert_equal 0, Corvid::EligibilityResponse.count
      end
    end
  end

  test "the spec's synthetic tokens and a 255 character token are valid" do
    accepted = [ RESPONSE_TOKEN, "rsp_408_changed", "a" * 255, "rsp_408.a:1-b", "9", "Z" ]

    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) do
        accepted.each_with_index do |token, index|
          entry = build_record(response_token: token, member_identifier: "mbr_408_ok_#{index}")
          assert entry.save, "#{token.inspect} #{entry.errors.full_messages.inspect}"
          assert_equal token, entry.response_token
        end
      end
    end
  end

  test "instance delete raises and leaves the persisted row" do
    entry = persist!
    token = entry.response_token

    with_tenant(TENANT_A) do
      assert_no_queries do
        assert_raises(ActiveRecord::ReadOnlyRecord) { entry.delete }
      end

      refute entry.destroyed?
      refute entry.frozen?
      assert_equal token, entry.response_token
      assert Corvid::EligibilityResponse.exists?(entry.id)
    end
  end

  test "class delete always raises and does not remove rows" do
    first = persist!
    second = persist!(member_identifier: OTHER_MEMBER)

    with_tenant(TENANT_A) do
      assert_no_queries do
        assert_raises(ActiveRecord::ReadOnlyRecord) do
          Corvid::EligibilityResponse.delete(first.id)
        end
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        Corvid::EligibilityResponse.delete([ first.id, second.id ])
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::EligibilityResponse.delete(nil) }
      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::EligibilityResponse.delete([]) }

      assert Corvid::EligibilityResponse.exists?(first.id)
      assert Corvid::EligibilityResponse.exists?(second.id)
    end
  end

  test "class delete raises without a tenant context" do
    entry = persist!

    assert_no_queries do
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        Corvid::EligibilityResponse.delete(entry.id)
      end
    end
    assert_equal 1, Corvid::EligibilityResponse.unscoped.where(id: entry.id).count
  end

  test "increment! on a persisted row raises and leaves the id" do
    entry = persist!
    original_id = entry.id

    with_tenant(TENANT_A) do
      assert_no_queries do
        assert_raises(ActiveRecord::ReadOnlyRecord) { entry.increment!(:id) }
      end
      assert_equal original_id, entry.id
      assert_equal original_id, Corvid::EligibilityResponse.find(original_id).id
    end
  end

  test "decrement! on a persisted row raises and leaves the id" do
    entry = persist!
    original_id = entry.id

    with_tenant(TENANT_A) do
      assert_no_queries do
        assert_raises(ActiveRecord::ReadOnlyRecord) { entry.decrement!(:id) }
      end
      assert_equal original_id, entry.id
      assert_equal original_id, Corvid::EligibilityResponse.find(original_id).id
    end
  end

  test "toggle! on a persisted row raises and does not change the token" do
    entry = persist!
    token = entry.response_token

    with_tenant(TENANT_A) do
      assert_raises(ActiveRecord::ReadOnlyRecord) { entry.toggle!(:response_token) }
      assert_equal token, entry.response_token
      assert_equal token, Corvid::EligibilityResponse.find(entry.id).response_token
    end
  end

  test "bulk relation SQL is not guarded" do
    entry = persist!

    with_tenant(TENANT_A) do
      Corvid::EligibilityResponse.where(id: entry.id).update_all(response_token: "rsp_408_bulk")
      assert_equal "rsp_408_bulk", entry.reload.response_token

      Corvid::EligibilityResponse.where(id: entry.id).delete_all
      refute Corvid::EligibilityResponse.exists?(entry.id)
    end

    persist!
    Corvid::EligibilityResponse.unscoped.delete_all
    assert_equal 0, Corvid::EligibilityResponse.unscoped.count
  end

  private

  def build_record(**attrs)
    Corvid::EligibilityResponse.new(
      {
        member_identifier: MEMBER,
        payer_identifier: PAYER,
        response_token: RESPONSE_TOKEN,
        responded_at: RESPONDED_AT,
        facility_identifier: FACILITY
      }.merge(attrs)
    )
  end

  def persist!(**attrs)
    travel_to(RESPONDED_AT) do
      with_tenant(TENANT_A) { build_record(**attrs).tap(&:save!) }
    end
  end
end
