# frozen_string_literal: true

require "test_helper"

class Corvid::Api::V1::DecisionsControllerTest < ActionDispatch::IntegrationTest
  TENANT = "tenant_test"

  setup do
    Corvid::TenantContext.reset!
    Corvid::PrcEligibilityDecision.unscoped.delete_all
    Corvid::TenantContext.current_tenant_identifier = TENANT
    principal = Struct.new(:tenant_identifier).new(TENANT)
    Corvid.configuration.api_authenticator = ->(_request) { principal }

    @d1 = Corvid::PrcEligibilityDecision.create!(
      tenant_identifier: TENANT,
      person_identifier: "pt_a",
      facility_identifier: "fac_demo",
      decided_at: 2.hours.ago,
      as_of_date: Date.current,
      eligible: true,
      reason_codes: []
    )
    @d2 = Corvid::PrcEligibilityDecision.create!(
      tenant_identifier: TENANT,
      person_identifier: "pt_b",
      facility_identifier: "fac_demo",
      decided_at: 1.hour.ago,
      as_of_date: Date.current,
      eligible: false,
      reason_codes: [ "not_enrolled" ]
    )
  end

  teardown do
    Corvid.configuration.api_authenticator = nil
    Corvid::TenantContext.reset!
  end

  def headers
    { "X-Tenant-Identifier" => TENANT }
  end

  test "index returns recent decisions" do
    get "/corvid/api/v1/decisions", headers: headers
    assert_response :success
    rows = JSON.parse(response.body)
    assert_equal 2, rows.size
    assert_equal @d2.id, rows.first["id"], "ordered recent-first"
  end

  test "index filters by eligible=false" do
    get "/corvid/api/v1/decisions", params: { eligible: "false" }, headers: headers
    assert_response :success
    rows = JSON.parse(response.body)
    assert_equal 1, rows.size
    refute rows.first["eligible"]
  end

  test "index filters by person_identifier" do
    get "/corvid/api/v1/decisions", params: { person_identifier: "pt_a" }, headers: headers
    assert_response :success
    rows = JSON.parse(response.body)
    assert_equal 1, rows.size
    assert_equal "pt_a", rows.first["person_identifier"]
  end

  test "show returns the full decision detail" do
    get "/corvid/api/v1/decisions/#{@d1.id}", headers: headers
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal @d1.id, body["id"]
    assert body.key?("verification_snapshot_hash"), "detail includes provenance"
    assert body.key?("decided_by_identifier")
  end

  test "show exposes verification_snapshot_key_version alongside verification_snapshot_hash" do
    snapshot_hash = "e" * 64
    key_version = "v1-test"
    @d1.update!(
      verification_snapshot_hash: snapshot_hash,
      verification_snapshot_key_version: key_version
    )

    get "/corvid/api/v1/decisions/#{@d1.id}", headers: headers
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal snapshot_hash, body["verification_snapshot_hash"]
    assert_equal key_version, body["verification_snapshot_key_version"]
  end

  test "show returns 404 for unknown id" do
    get "/corvid/api/v1/decisions/999999999", headers: headers
    assert_response :not_found
  end

  test "missing tenant header proceeds under the authenticated principal's tenant" do
    Corvid::TenantContext.reset!

    get "/corvid/api/v1/decisions", headers: {}

    assert_response :success
    rows = JSON.parse(response.body)
    assert_equal [ @d2.id, @d1.id ], rows.map { |row| row["id"] }
  end

  test "show returns nil verification_snapshot_hash for legacy row with hash and nil key version" do
    legacy_hash = "d" * 64
    @d1.update_columns(
      verification_snapshot_hash: legacy_hash,
      verification_snapshot_key_version: nil
    )

    get "/corvid/api/v1/decisions/#{@d1.id}", headers: headers
    assert_response :success
    body = JSON.parse(response.body)

    assert_nil body["verification_snapshot_hash"]
    assert_nil body["verification_snapshot_key_version"]
  end
end
