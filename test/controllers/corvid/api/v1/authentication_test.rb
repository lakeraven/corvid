# frozen_string_literal: true

require "test_helper"

# The authentication seam every /corvid/api/v1 endpoint sits behind (#604).
#
# The host supplies `Corvid.configuration.api_authenticator`, a callable that
# receives the request and returns a principal (anything responding to
# `tenant_identifier`) or nil/false. The tenant comes from that principal, not
# from a header the caller chooses. No authenticator means the API refuses
# everything.
class Corvid::Api::V1::AuthenticationTest < ActionDispatch::IntegrationTest
  TENANT_A = "tenant_a"
  TENANT_B = "tenant_b"

  DECISIONS_PATH = "/corvid/api/v1/decisions"
  CHECK_PATH = "/corvid/api/v1/eligibility/check"

  NOT_CONFIGURED = { "error" => "api authentication not configured" }.freeze
  UNAUTHENTICATED = { "error" => "unauthenticated" }.freeze
  UNDETERMINED = { "error" => "authentication could not be determined" }.freeze
  TENANT_MISMATCH = { "error" => "tenant does not match credential" }.freeze

  Principal = Struct.new(:tenant_identifier)

  setup do
    Corvid::TenantContext.reset!
    Corvid.configure { |c| c.adapter = Corvid::Adapters::MockAdapter.new }
    Corvid::PrcEligibilityDecision.unscoped.delete_all

    @a1 = create_decision(TENANT_A, "pt_a")
    @a2 = create_decision(TENANT_A, "pt_a2")
    @b1 = create_decision(TENANT_B, "pt_b")

    Corvid.adapter.add_enrollment("pt_tp",
                                  enrolled: true, tribe_name: "Demo Tribe",
                                  tribe_code: "DEMO", member_status: "enrolled",
                                  confidence: :verified)

    Corvid::TenantContext.reset!
  end

  teardown do
    # Guarded so that, before the accessor exists, a test that never touched
    # the authenticator reports its own failure rather than a teardown error.
    config = Corvid.configuration
    config.api_authenticator = nil if config.respond_to?(:api_authenticator=)
    Corvid::TenantContext.reset!
  end

  # -- helpers ----------------------------------------------------------------

  def create_decision(tenant, person_id)
    Corvid::TenantContext.with_tenant(tenant) do
      Corvid::PrcEligibilityDecision.create!(
        tenant_identifier: tenant,
        person_identifier: person_id,
        facility_identifier: "fac_demo",
        decided_at: 1.hour.ago,
        as_of_date: Date.current,
        eligible: true,
        reason_codes: []
      )
    end
  end

  def decision_count
    Corvid::PrcEligibilityDecision.unscoped.count
  end

  def check_body(person_id = "pt_tp")
    {
      person_identifier: person_id,
      facility: {
        identifier: "fac_demo",
        contracted_tribe_code: "DEMO",
        requires_on_reservation: false,
        requires_ssn_on_file: false
      }
    }.to_json
  end

  def json_headers(extra = {})
    { "Content-Type" => "application/json" }.merge(extra)
  end

  def tenant_header(tenant)
    { "X-Tenant-Identifier" => tenant }
  end

  def json_body
    JSON.parse(response.body)
  end

  # Installs an authenticator that records each call and the tenant context it
  # observed, then returns `result` (or the value of the block).
  def install_authenticator(result = nil, &block)
    @auth_calls = []
    @tenant_seen_by_authenticator = []
    Corvid.configuration.api_authenticator = lambda do |request|
      @auth_calls << request
      @tenant_seen_by_authenticator << Corvid::TenantContext.current_tenant_identifier
      block ? block.call(request) : result
    end
  end

  def authenticate_as(tenant)
    install_authenticator(Principal.new(tenant))
  end

  def assert_refused(expected_body, status: :unauthorized)
    assert_response status
    assert_equal expected_body, json_body
    if status == :unauthorized
      assert response.headers["WWW-Authenticate"].present?, "401 carries WWW-Authenticate"
    end
    assert_nil Corvid::TenantContext.current_tenant_identifier, "no tenant left on the thread"
  end

  def assert_authenticator_saw_no_tenant
    assert_equal 1, @auth_calls.size, "authenticator consulted exactly once"
    assert_equal [ nil ], @tenant_seen_by_authenticator, "no tenant context before authentication"
  end

  def refute_any_decision_data(body_text)
    %w[pt_a pt_a2 pt_b].each { |person| refute_includes body_text, person }
  end

  # -- no authenticator configured: fail closed -------------------------------

  test "decisions index is refused with 401 when no authenticator is configured" do
    get DECISIONS_PATH, headers: tenant_header(TENANT_A)

    assert_refused NOT_CONFIGURED
    refute_any_decision_data response.body
  end

  test "decisions index without a tenant header is refused with 401 when no authenticator is configured" do
    get DECISIONS_PATH

    assert_refused NOT_CONFIGURED
  end

  test "decisions show is refused with 401 when no authenticator is configured" do
    get "#{DECISIONS_PATH}/#{@a1.id}", headers: tenant_header(TENANT_A)

    assert_refused NOT_CONFIGURED
    refute_any_decision_data response.body
  end

  test "eligibility check is refused with 401 and persists nothing when no authenticator is configured" do
    before = decision_count

    post CHECK_PATH, params: check_body, headers: json_headers(tenant_header(TENANT_A))

    assert_refused NOT_CONFIGURED
    assert_equal before, decision_count, "the action did not run"
  end

  # -- the authenticator is consulted first, once, with the request -----------

  test "authenticator is called exactly once with the ActionDispatch request" do
    seen_class_ok = nil
    seen_marker = nil
    install_authenticator do |request|
      seen_class_ok = request.is_a?(ActionDispatch::Request)
      seen_marker = request.headers["X-Synthetic-Marker"]
      Principal.new(TENANT_A)
    end

    get DECISIONS_PATH, headers: { "X-Synthetic-Marker" => "marker-123" }

    assert_response :success
    assert_equal 1, @auth_calls.size
    assert seen_class_ok, "authenticator receives an ActionDispatch::Request"
    assert_equal "marker-123", seen_marker
  end

  test "authenticator runs before any tenant context is set even when a header names a tenant" do
    authenticate_as(TENANT_A)

    get DECISIONS_PATH, headers: tenant_header(TENANT_A)

    assert_response :success
    assert_authenticator_saw_no_tenant
  end

  # -- authenticator says no --------------------------------------------------

  test "authenticator returning nil is refused with 401 unauthenticated" do
    install_authenticator(nil)

    get DECISIONS_PATH, headers: tenant_header(TENANT_A)

    assert_refused UNAUTHENTICATED
    assert_authenticator_saw_no_tenant
    refute_any_decision_data response.body
  end

  test "authenticator returning false is refused with 401 unauthenticated" do
    install_authenticator(false)

    get DECISIONS_PATH, headers: tenant_header(TENANT_A)

    assert_refused UNAUTHENTICATED
    assert_authenticator_saw_no_tenant
    refute_any_decision_data response.body
  end

  test "eligibility check persists nothing when the authenticator returns nil" do
    install_authenticator(nil)
    before = decision_count

    post CHECK_PATH, params: check_body, headers: json_headers(tenant_header(TENANT_A))

    assert_refused UNAUTHENTICATED
    assert_authenticator_saw_no_tenant
    assert_equal before, decision_count, "the action did not run"
  end

  # -- authenticator could not determine --------------------------------------

  test "authenticator raising is refused with 401 and does not leak the exception message" do
    install_authenticator { |_request| raise StandardError, "boom-secret-detail" }

    get DECISIONS_PATH, headers: tenant_header(TENANT_A)

    assert_refused UNDETERMINED
    assert_authenticator_saw_no_tenant
    refute_includes response.body, "boom-secret-detail"
    refute_any_decision_data response.body
  end

  test "authenticator raising a StandardError subclass is refused with 401 on the eligibility check" do
    install_authenticator { |_request| raise KeyError, "boom-secret-detail" }
    before = decision_count

    post CHECK_PATH, params: check_body, headers: json_headers(tenant_header(TENANT_A))

    assert_refused UNDETERMINED
    assert_authenticator_saw_no_tenant
    refute_includes response.body, "boom-secret-detail"
    assert_equal before, decision_count, "the action did not run"
  end

  test "principal that does not respond to tenant_identifier is refused with 401" do
    install_authenticator(Object.new)

    get DECISIONS_PATH, headers: tenant_header(TENANT_A)

    assert_refused UNDETERMINED
    assert_authenticator_saw_no_tenant
    refute_any_decision_data response.body
  end

  test "bare true from the authenticator is not a principal and is refused with 401" do
    install_authenticator(true)

    get DECISIONS_PATH, headers: tenant_header(TENANT_A)

    assert_refused UNDETERMINED
    assert_authenticator_saw_no_tenant
  end

  {
    "nil" => nil,
    "a Symbol" => :tenant_a,
    "an Integer" => 42,
    "an empty String" => "",
    "a whitespace-only String" => " \t\n"
  }.each do |label, bad_tenant|
    test "principal whose tenant_identifier is #{label} is refused with 401" do
      install_authenticator(Principal.new(bad_tenant))

      get DECISIONS_PATH, headers: tenant_header(TENANT_A)

      assert_refused UNDETERMINED
      assert_authenticator_saw_no_tenant
      refute_any_decision_data response.body
    end

    test "eligibility check persists nothing when the principal's tenant_identifier is #{label}" do
      install_authenticator(Principal.new(bad_tenant))
      before = decision_count

      post CHECK_PATH, params: check_body, headers: json_headers(tenant_header(TENANT_A))

      assert_refused UNDETERMINED
      assert_equal before, decision_count, "the action did not run"
    end
  end

  # -- authenticated principal: tenant comes from the credential --------------

  test "index without a tenant header returns only the principal's tenant rows" do
    authenticate_as(TENANT_A)

    get DECISIONS_PATH

    assert_response :success
    ids = json_body.map { |row| row["id"] }
    assert_equal [ @a1.id, @a2.id ].sort, ids.sort
    refute_includes ids, @b1.id
    assert_nil Corvid::TenantContext.current_tenant_identifier, "tenant not leaked onto the thread"
  end

  test "index with a header equal to the principal's tenant proceeds" do
    authenticate_as(TENANT_A)

    get DECISIONS_PATH, headers: tenant_header(TENANT_A)

    assert_response :success
    ids = json_body.map { |row| row["id"] }
    assert_equal [ @a1.id, @a2.id ].sort, ids.sort
    assert_nil Corvid::TenantContext.current_tenant_identifier, "tenant not leaked onto the thread"
  end

  test "index for the other principal returns only that tenant's rows" do
    authenticate_as(TENANT_B)

    get DECISIONS_PATH

    assert_response :success
    assert_equal [ @b1.id ], json_body.map { |row| row["id"] }
  end

  test "show of the principal's own decision succeeds without a tenant header" do
    authenticate_as(TENANT_A)

    get "#{DECISIONS_PATH}/#{@a1.id}"

    assert_response :success
    assert_equal @a1.id, json_body["id"]
    assert_nil Corvid::TenantContext.current_tenant_identifier, "tenant not leaked onto the thread"
  end

  test "eligibility check without a tenant header persists the decision under the principal's tenant" do
    authenticate_as(TENANT_A)
    before = decision_count

    post CHECK_PATH, params: check_body, headers: json_headers

    assert_response :success
    assert_equal before + 1, decision_count
    decision = Corvid::PrcEligibilityDecision.unscoped.find(json_body["decision_id"])
    assert_equal TENANT_A, decision.tenant_identifier
    assert_nil Corvid::TenantContext.current_tenant_identifier, "tenant not leaked onto the thread"
  end

  test "eligibility check with a header equal to the principal's tenant proceeds" do
    authenticate_as(TENANT_A)

    post CHECK_PATH, params: check_body, headers: json_headers(tenant_header(TENANT_A))

    assert_response :success
    decision = Corvid::PrcEligibilityDecision.unscoped.find(json_body["decision_id"])
    assert_equal TENANT_A, decision.tenant_identifier
  end

  # -- a header cannot move the caller to another tenant ----------------------

  test "index with a header naming another tenant is refused with 403 and returns no data" do
    authenticate_as(TENANT_A)

    get DECISIONS_PATH, headers: tenant_header(TENANT_B)

    assert_refused TENANT_MISMATCH, status: :forbidden
    refute_any_decision_data response.body
  end

  test "eligibility check with a header naming another tenant is refused with 403 and persists nothing" do
    authenticate_as(TENANT_A)
    before = decision_count

    post CHECK_PATH, params: check_body, headers: json_headers(tenant_header(TENANT_B))

    assert_refused TENANT_MISMATCH, status: :forbidden
    assert_equal before, decision_count, "the action did not run"
  end

  test "show of another tenant's decision is 404 without a tenant header" do
    authenticate_as(TENANT_A)

    get "#{DECISIONS_PATH}/#{@b1.id}"

    assert_response :not_found
    refute_includes response.body, "pt_b"
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  test "show of another tenant's decision is 404 with a header naming the principal's own tenant" do
    authenticate_as(TENANT_A)

    get "#{DECISIONS_PATH}/#{@b1.id}", headers: tenant_header(TENANT_A)

    assert_response :not_found
    refute_includes response.body, "pt_b"
  end

  test "show of another tenant's decision is 403 with a header naming that tenant" do
    authenticate_as(TENANT_A)

    get "#{DECISIONS_PATH}/#{@b1.id}", headers: tenant_header(TENANT_B)

    assert_refused TENANT_MISMATCH, status: :forbidden
    refute_includes response.body, "pt_b"
  end

  # -- the request leaves the thread's tenant context as it found it ----------

  test "an authenticated request restores the tenant context that was set before it" do
    authenticate_as(TENANT_A)
    Corvid::TenantContext.current_tenant_identifier = "tenant_outer"

    get DECISIONS_PATH

    assert_response :success
    assert_equal [ @a1.id, @a2.id ].sort, json_body.map { |row| row["id"] }.sort
    assert_equal "tenant_outer", Corvid::TenantContext.current_tenant_identifier
  end

  test "a request whose action raises still restores the tenant context" do
    authenticate_as(TENANT_A)

    get "#{DECISIONS_PATH}/999999999"

    assert_response :not_found
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end
end
