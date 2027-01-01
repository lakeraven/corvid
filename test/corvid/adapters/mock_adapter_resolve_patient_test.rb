# frozen_string_literal: true

require "test_helper"

class Corvid::Adapters::MockAdapterResolvePatientTest < ActiveSupport::TestCase
  FACILITY = "SEA"
  TENANT_A = "tnt_mock_resolve_pt_a"
  TENANT_B = "tnt_mock_resolve_pt_b"
  LOCAL_ID = "12345"
  LONG_LOCAL_ID = "RPMS_LOCAL_ID_9F3C8B2A1D0E7F6A5B4C3D2E1F09876543210"

  setup do
    @adapter = Corvid::Adapters::MockAdapter.new
  end

  test "resolve_patient returns the same pt_ token for the same tenant facility and local_id" do
    with_tenant(TENANT_A) do
      first = @adapter.resolve_patient(facility: FACILITY, local_id: LOCAL_ID)
      second = @adapter.resolve_patient(facility: FACILITY, local_id: LOCAL_ID)
      assert_match(/\Apt_/, first.to_s)
      assert_equal first, second
    end
  end

  test "resolve_patient returns a different token when tenant changes" do
    token_a = with_tenant(TENANT_A) { @adapter.resolve_patient(facility: FACILITY, local_id: LOCAL_ID) }
    token_b = with_tenant(TENANT_B) { @adapter.resolve_patient(facility: FACILITY, local_id: LOCAL_ID) }
    refute_equal token_a, token_b
  end

  test "resolve_patient returns a different token when facility changes" do
    with_tenant(TENANT_A) do
      sea = @adapter.resolve_patient(facility: "SEA", local_id: LOCAL_ID)
      anc = @adapter.resolve_patient(facility: "ANC", local_id: LOCAL_ID)
      refute_equal sea, anc
    end
  end

  test "resolve_patient returns a different token when local_id changes" do
    with_tenant(TENANT_A) do
      one = @adapter.resolve_patient(facility: FACILITY, local_id: LOCAL_ID)
      two = @adapter.resolve_patient(facility: FACILITY, local_id: "67890")
      refute_equal one, two
    end
  end

  test "resolve_patient returns nil for a blank local_id" do
    with_tenant(TENANT_A) do
      assert_nil @adapter.resolve_patient(facility: FACILITY, local_id: "")
      assert_nil @adapter.resolve_patient(facility: FACILITY, local_id: "   ")
      assert_nil @adapter.resolve_patient(facility: FACILITY, local_id: nil)
    end
  end

  test "resolve_patient token does not embed the local_id" do
    with_tenant(TENANT_A) do
      token = @adapter.resolve_patient(facility: FACILITY, local_id: LONG_LOCAL_ID)
      assert_match(/\Apt_/, token.to_s)
      refute_includes token.to_s, LONG_LOCAL_ID
    end
  end

  test "mark_unresolvable makes resolve_patient return nil for that local_id" do
    with_tenant(TENANT_A) do
      assert_match(/\Apt_/, @adapter.resolve_patient(facility: FACILITY, local_id: LOCAL_ID).to_s)
      @adapter.mark_unresolvable(LOCAL_ID)
      assert_nil @adapter.resolve_patient(facility: FACILITY, local_id: LOCAL_ID)
    end
  end
end
