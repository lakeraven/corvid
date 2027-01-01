# frozen_string_literal: true

require "minitest/autorun"
require "date"
require "fileutils"
require "tmpdir"
require "yaml"
require "corvid"
require "corvid/claims/adapters/fixture"

class Corvid::Claims::FixtureAdapterTest < Minitest::Test
  TENANT = "tnt_inbound_fixture"
  RECEIVED_ON = Date.new(2001, 3, 17)

  # Values used only inside fixture YAML; must never appear on normalized claims.
  FIXTURE_NAME = "TEST PATIENT 1257"
  FIXTURE_DOB = "2001-03-17"
  FIXTURE_MEMBER = "MBR-SYN-1257-001"
  FIXTURE_CONTROL = "CTL-SYN-1257-001"
  FIXTURE_RENDERING_NPI = "0000001257"
  FIXTURE_PAYER_NAME = "SYNTHETIC PAYER 1257"
  FIXTURE_DIAGNOSIS = "ZZZ.TEST1"

  FORBIDDEN_FRAGMENTS = [
    FIXTURE_NAME,
    FIXTURE_DOB,
    FIXTURE_MEMBER,
    FIXTURE_CONTROL,
    FIXTURE_RENDERING_NPI,
    FIXTURE_PAYER_NAME,
    FIXTURE_DIAGNOSIS
  ].freeze

  VAULT_TOKEN = /\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/

  def setup
    @vault = Corvid::Adapters::MockAdapter.new
    @vault.reset!
    Corvid.configure { |c| c.adapter = @vault }
    @adapter = Corvid::Claims::Adapters::Fixture.new(vault: @vault)
  end

  def test_shipped_fixture_dir_holds_one_professional_claim_line_99213
    Corvid::TenantContext.with_tenant(TENANT) do
      claims = @adapter.fetch_inbound_claims(since: nil)
      assert_equal 1, claims.size
      claim = claims.first
      assert_equal :professional, claim.claim_type
      assert_equal 1, claim.lines.size
      assert_equal "99213", claim.lines.first.procedure_code
      assert_equal TENANT, claim.tenant_identifier
    end
  end

  def test_since_filters_on_received_on
    dir = write_fixture_dir(
      [
        { filename: "a.yml", received_on: RECEIVED_ON },
        { filename: "b.yml", received_on: RECEIVED_ON + 1 }
      ]
    )
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      all = adapter.fetch_inbound_claims(since: nil)
      assert_equal 2, all.size

      one_day = adapter.fetch_inbound_claims(since: RECEIVED_ON + 1)
      assert_equal 1, one_day.size
    end
  end

  def test_missing_received_on_raises_malformed_claim
    dir = write_fixture_dir([ { filename: "bad.yml", received_on: :omit } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      error = assert_raises(Corvid::Claims::Adapters::Fixture::MalformedClaim) do
        adapter.fetch_inbound_claims(since: nil)
      end
      assert_match(/bad\.yml/, error.message)
      FORBIDDEN_FRAGMENTS.each { |fragment| refute_includes error.message, fragment }
    end
  end

  def test_fetch_without_tenant_raises_before_vault
    Corvid::TenantContext.reset!
    vault_stores = 0
    @vault.define_singleton_method(:store_blob) do |**|
      vault_stores += 1
      "sf_01RISE"
    end

    assert_raises(Corvid::MissingTenantContextError) do
      @adapter.fetch_inbound_claims(since: nil)
    end
    assert_equal 0, vault_stores
  end

  def test_unregistered_patient_yields_unmatched_token
    dir = write_fixture_dir([ { filename: "unmatched.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      claim = adapter.fetch_inbound_claims(since: nil).first
      assert_equal :unmatched, claim.patient_token
    end
  end

  def test_normalized_claim_contains_no_fixture_demographics_or_codes
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      claim = adapter.fetch_inbound_claims(since: nil).first
      refute_forbidden_values_present(claim)
      refute_forbidden_values_present(claim.inspect)
    end
  end

  def test_send_remittance_raises_unsupported_operation
    Corvid::TenantContext.with_tenant(TENANT) do
      error = assert_raises(Corvid::Adapters::UnsupportedOperation) do
        @adapter.send_remittance([])
      end
      assert_equal :claims_intake, error.port
      assert_equal :send_remittance, error.operation
    end
  end

  def test_identifying_tokens_match_vault_shape
    dir = write_fixture_dir([ { filename: "tokens.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      claim = adapter.fetch_inbound_claims(since: nil).first
      assert claim.patient_token == :unmatched || claim.patient_token.match?(VAULT_TOKEN)
      assert_match VAULT_TOKEN, claim.source_file_token
      assert_match VAULT_TOKEN, claim.claim_control_token
      token = claim.lines.first.rendering_clinician_token
      assert token.nil? || token.match?(VAULT_TOKEN),
             "rendering_clinician_token must be nil or a vault token"
    end
  end

  private

  def fixture_adapter_for(dir)
    Corvid::Claims::Adapters::Fixture.new(vault: @vault, dir: dir)
  end

  def minimal_claim_yaml(received_on:)
    {
      "received_on" => received_on.iso8601,
      "claim_type" => "professional",
      "control_number" => FIXTURE_CONTROL,
      "patient" => {
        "name" => FIXTURE_NAME,
        "date_of_birth" => FIXTURE_DOB,
        "member_id" => FIXTURE_MEMBER
      },
      "billing_provider_npi" => "1234567890",
      "diagnosis_codes" => [ FIXTURE_DIAGNOSIS ],
      "other_payers" => [
        { "name" => FIXTURE_PAYER_NAME, "paid_cents" => 500, "currency" => "USD" }
      ],
      "lines" => [
        {
          "line_number" => 1,
          "procedure_code" => "99213",
          "modifiers" => [],
          "units" => 1,
          "service_date_from" => RECEIVED_ON.iso8601,
          "service_date_to" => RECEIVED_ON.iso8601,
          "billed_cents" => 12_500,
          "currency" => "USD",
          "rendering_npi" => FIXTURE_RENDERING_NPI
        }
      ]
    }
  end

  def write_fixture_dir(specs)
    Dir.mktmpdir("inbound_claim_fixtures") do |dir|
      specs.each do |spec|
        body = minimal_claim_yaml(received_on: spec[:received_on])
        body.delete("received_on") if spec[:received_on] == :omit
        File.write(File.join(dir, spec[:filename]), body.to_yaml)
      end
      # Caller must use dir before block ends — copy to persistent temp.
      @persistent_dir = File.join(Dir.tmpdir, "corvid_claim_fixture_#{Process.pid}")
      FileUtils.rm_rf(@persistent_dir)
      FileUtils.cp_r(dir, @persistent_dir)
    end
    @persistent_dir
  end

  def refute_forbidden_values_present(value)
    strings = collect_strings(value)
    blob = strings.join("\n")
    FORBIDDEN_FRAGMENTS.each do |fragment|
      refute_includes blob, fragment, "normalized claim must not carry fixture identifying data"
    end
  end

  def collect_strings(value, out = [])
    case value
    when String
      out << value
    when Symbol
      out << value.to_s unless value == :unmatched
    when Array
      value.each { |element| collect_strings(element, out) }
    when Hash
      value.each_value { |element| collect_strings(element, out) }
    else
      collect_strings(value.instance_variables.map { |ivar| value.instance_variable_get(ivar) }, out) if value.respond_to?(:instance_variables)
    end
    out
  end
end