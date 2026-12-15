# frozen_string_literal: true

require "test_helper"

# Edge cases of the JSON API authentication seam (#604) beyond the spec in
# authentication_test.rb: fail-closed handling of a present-but-empty tenant
# header, no tenant context visible to the authenticator even when one was set
# outside the request, and exception logging by class only.
class Corvid::Api::V1::AuthenticationEdgeTest < ActionDispatch::IntegrationTest
  Principal = Struct.new(:tenant_identifier)

  DECISIONS_PATH = "/corvid/api/v1/decisions"

  setup do
    Corvid::TenantContext.reset!
    Corvid::PrcEligibilityDecision.unscoped.delete_all
  end

  teardown do
    Corvid.configuration.api_authenticator = nil
    Corvid::TenantContext.reset!
  end

  test "a present but empty tenant header is refused with 403" do
    Corvid.configuration.api_authenticator = ->(_request) { Principal.new("tenant_a") }

    get DECISIONS_PATH, headers: { "X-Tenant-Identifier" => "" }

    assert_response :forbidden
    assert_equal({ "error" => "tenant does not match credential" }, JSON.parse(response.body))
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  test "a tenant header differing only in case is refused with 403" do
    Corvid.configuration.api_authenticator = ->(_request) { Principal.new("tenant_a") }

    get DECISIONS_PATH, headers: { "X-Tenant-Identifier" => "TENANT_A" }

    assert_response :forbidden
  end

  test "the authenticator sees no tenant even when one was set before the request" do
    seen = []
    Corvid.configuration.api_authenticator = lambda do |_request|
      seen << Corvid::TenantContext.current_tenant_identifier
      Principal.new("tenant_a")
    end
    Corvid::TenantContext.current_tenant_identifier = "tenant_outer"

    get DECISIONS_PATH

    assert_response :success
    assert_equal [ nil ], seen
    assert_equal "tenant_outer", Corvid::TenantContext.current_tenant_identifier
  end

  test "a raising authenticator restores the outer tenant and logs the class without the message" do
    Corvid.configuration.api_authenticator = ->(_request) { raise ArgumentError, "synthetic-secret-detail" }
    Corvid::TenantContext.current_tenant_identifier = "tenant_outer"
    log = StringIO.new
    original_logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)

    begin
      get DECISIONS_PATH
    ensure
      Rails.logger = original_logger
    end

    assert_response :unauthorized
    assert_equal 'Bearer realm="corvid"', response.headers["WWW-Authenticate"]
    assert_includes log.string, "ArgumentError"
    refute_includes log.string, "synthetic-secret-detail"
    assert_equal "tenant_outer", Corvid::TenantContext.current_tenant_identifier
  end

  test "a principal whose tenant_identifier raises is refused with 401" do
    principal = Object.new
    def principal.tenant_identifier = raise(KeyError, "synthetic-secret-detail")
    Corvid.configuration.api_authenticator = ->(_request) { principal }

    get DECISIONS_PATH

    assert_response :unauthorized
    assert_equal({ "error" => "authentication could not be determined" }, JSON.parse(response.body))
  end
end
