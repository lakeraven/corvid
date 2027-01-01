# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "date"
require "fileutils"
require "money"
require "tmpdir"
require "yaml"
require "corvid"
require "corvid/adapter_error"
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
  FIXTURE_DIAGNOSIS_TWO = "ZZZ.TEST2"
  FIXTURE_SUBSCRIBER_NAME = "TEST SUBSCRIBER 1257"
  FIXTURE_SUBSCRIBER_DOB = "2000-04-01"
  FIXTURE_SUBSCRIBER_MEMBER = "MBR-SUB-SYN-1257"

  FORBIDDEN_FRAGMENTS = [
    FIXTURE_NAME,
    FIXTURE_DOB,
    FIXTURE_MEMBER,
    FIXTURE_CONTROL,
    FIXTURE_RENDERING_NPI,
    FIXTURE_PAYER_NAME,
    FIXTURE_DIAGNOSIS,
    FIXTURE_DIAGNOSIS_TWO,
    FIXTURE_SUBSCRIBER_NAME,
    FIXTURE_SUBSCRIBER_DOB,
    FIXTURE_SUBSCRIBER_MEMBER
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

  def test_since_with_non_date_non_nil_raises_argument_error
    assert_raises(ArgumentError) { @adapter.fetch_inbound_claims(since: "2001-03-17") }
    assert_raises(ArgumentError) { @adapter.fetch_inbound_claims(since: RECEIVED_ON.to_time) }
  end

  def test_missing_received_on_raises_malformed_claim
    dir = write_fixture_dir([ { filename: "bad.yml", received_on: :omit } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      error = assert_raises(Corvid::Claims::Adapters::Fixture::MalformedClaim) do
        adapter.fetch_inbound_claims(since: nil)
      end
      assert_match(/bad\.yml/, error.message)
      assert_error_bears_no_fixture_leak(error)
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

  def test_registered_patient_yields_vault_token
    patient = patient_demographics_hash
    @vault.register_patient_demographics("pt_01REG1257", patient)

    dir = write_fixture_dir([ { filename: "registered.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      claim = adapter.fetch_inbound_claims(since: nil).first
      assert_equal "pt_01REG1257", claim.patient_token
    end
  end

  def test_two_diagnosis_codes_store_one_diagnosis_blob_and_all_expected_kinds
    body = minimal_claim_yaml(received_on: RECEIVED_ON)
    body["diagnosis_codes"] = [ FIXTURE_DIAGNOSIS, FIXTURE_DIAGNOSIS_TWO ]
    dir = write_fixture_dir([ { filename: "dx.yml", body: body } ])
    adapter = fixture_adapter_for(dir)
    calls = track_store_blob_calls

    Corvid::TenantContext.with_tenant(TENANT) do
      adapter.fetch_inbound_claims(since: nil)
    end

    kinds = calls.map { |call| call[:kind] }
    assert_equal 1, kinds.count(:diagnosis_codes)
    %i[source_file claim_control_number payer_name rendering_npi].each do |expected|
      assert_includes kinds, expected, "expected store_blob kind #{expected}"
    end
  end

  def test_absent_optional_fields_yield_nil_tokens_and_skip_their_blobs
    body = minimal_claim_yaml(received_on: RECEIVED_ON)
    body.delete("subscriber")
    body.delete("diagnosis_codes")
    body.delete("billing_provider_npi")
    body["lines"].first.delete("rendering_npi")
    body.delete("other_payers")
    dir = write_fixture_dir([ { filename: "sparse.yml", body: body } ])
    adapter = fixture_adapter_for(dir)
    calls = track_store_blob_calls

    Corvid::TenantContext.with_tenant(TENANT) do
      claim = adapter.fetch_inbound_claims(since: nil).first
      assert_nil claim.subscriber_token
      assert_nil claim.diagnosis_token
      assert_nil claim.billing_provider_npi
      assert_nil claim.lines.first.rendering_clinician_token
    end

    kinds = calls.map { |call| call[:kind] }
    refute_includes kinds, :diagnosis_codes
    refute_includes kinds, :rendering_npi
    refute_includes kinds, :payer_name
    assert_includes kinds, :source_file
    assert_includes kinds, :claim_control_number
  end

  def test_subscriber_present_yields_subscriber_token
    body = minimal_claim_yaml(received_on: RECEIVED_ON)
    body["subscriber"] = subscriber_demographics_hash
    dir = write_fixture_dir([ { filename: "sub.yml", body: body } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      claim = adapter.fetch_inbound_claims(since: nil).first
      assert_match VAULT_TOKEN, claim.subscriber_token
    end
  end

  def test_source_blob_bytes_match_file_bytes
    dir = write_fixture_dir([ { filename: "bytes.yml", received_on: RECEIVED_ON } ])
    path = File.join(dir, "bytes.yml")
    file_bytes = File.binread(path)
    calls = track_store_blob_calls
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      adapter.fetch_inbound_claims(since: nil)
    end

    source_calls = calls.select { |call| call[:kind] == :source_file }
    assert_equal 1, source_calls.size
    assert_equal file_bytes, source_calls.first[:bytes]
  end

  def test_malformed_billed_cents_string_raises_without_fixture_leak
    assert_malformed_fixture(
      filename: "billed_string.yml",
      mutate: lambda do |body|
        body["lines"].first["billed_cents"] = "12500"
      end
    )
  end

  def test_malformed_billed_cents_without_currency_raises_without_fixture_leak
    assert_malformed_fixture(
      filename: "billed_no_currency.yml",
      mutate: lambda do |body|
        body["lines"].first.delete("currency")
      end
    )
  end

  def test_malformed_paid_cents_without_currency_raises_without_fixture_leak
    assert_malformed_fixture(
      filename: "paid_no_currency.yml",
      mutate: lambda do |body|
        body["other_payers"].first.delete("currency")
      end
    )
  end

  def test_malformed_missing_control_number_raises_without_fixture_leak
    assert_malformed_fixture(
      filename: "no_control.yml",
      mutate: ->(body) { body.delete("control_number") }
    )
  end

  def test_malformed_missing_patient_raises_without_fixture_leak
    assert_malformed_fixture(
      filename: "no_patient.yml",
      mutate: ->(body) { body.delete("patient") }
    )
  end

  def test_malformed_top_level_not_hash_raises_without_fixture_leak
    dir = write_raw_fixture_dir("not_hash.yml" => "plain string\n")
    assert_malformed_fetch(dir, /not_hash\.yml/)
  end

  def test_malformed_invalid_yaml_syntax_raises_without_fixture_leak
    raw = <<~YAML
      received_on: #{RECEIVED_ON.iso8601}
      patient:
        name: #{FIXTURE_NAME}
        date_of_birth: #{FIXTURE_DOB}
        member_id: #{FIXTURE_MEMBER}
      control_number: #{FIXTURE_CONTROL}
      [broken
    YAML
    dir = write_raw_fixture_dir("syntax.yml" => raw)
    assert_malformed_fetch(dir, /syntax\.yml/)
  end

  def test_malformed_bad_service_date_raises_without_fixture_leak
    assert_malformed_fixture(
      filename: "bad_service_date.yml",
      mutate: ->(body) { body["lines"].first["service_date_from"] = "not-a-date" }
    )
  end

  def test_invalid_file_prevents_partial_results
    good = minimal_claim_yaml(received_on: RECEIVED_ON)
    bad = minimal_claim_yaml(received_on: RECEIVED_ON)
    bad.delete("patient")
    dir = write_fixture_dir(
      [
        { filename: "aaa_good.yml", body: good },
        { filename: "zzz_bad.yml", body: bad }
      ]
    )
    adapter = fixture_adapter_for(dir)
    calls = track_store_blob_calls

    Corvid::TenantContext.with_tenant(TENANT) do
      assert_raises(Corvid::Claims::Adapters::Fixture::MalformedClaim) do
        adapter.fetch_inbound_claims(since: nil)
      end
    end
    assert_empty calls, "malformed directory must not persist partial vault blobs"
  end

  def test_resolve_patient_nil_raises_without_producing_claim
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)
    @vault.define_singleton_method(:resolve_patient) { |_demographics| nil }

    Corvid::TenantContext.with_tenant(TENANT) do
      assert_raises(ArgumentError) do
        adapter.fetch_inbound_claims(since: nil)
      end
    end
  end

  def test_resolve_patient_non_token_raises_without_producing_claim
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)
    @vault.define_singleton_method(:resolve_patient) { |_demographics| "not-a-token" }

    Corvid::TenantContext.with_tenant(TENANT) do
      assert_raises(ArgumentError) do
        adapter.fetch_inbound_claims(since: nil)
      end
    end
  end

  def test_store_blob_nil_raises_without_producing_claim
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)
    @vault.define_singleton_method(:store_blob) { |**| nil }

    Corvid::TenantContext.with_tenant(TENANT) do
      assert_raises(ArgumentError) do
        adapter.fetch_inbound_claims(since: nil)
      end
    end
  end

  def test_store_blob_non_token_raises_without_producing_claim
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)
    @vault.define_singleton_method(:store_blob) { |**| "not-a-vault-token" }

    Corvid::TenantContext.with_tenant(TENANT) do
      assert_raises(ArgumentError) do
        adapter.fetch_inbound_claims(since: nil)
      end
    end
  end

  def test_normalized_claim_contains_no_fixture_demographics_or_codes
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      claim = adapter.fetch_inbound_claims(since: nil).first
      refute_forbidden_values_present(claim)
      inspect_text = claim.inspect
      FORBIDDEN_FRAGMENTS.each do |fragment|
        refute_includes inspect_text, fragment, "claim.inspect must not carry fixture identifying data"
      end
    end
  end

  def test_fixture_dir_that_does_not_exist_raises_argument_error
    missing = File.join(Dir.tmpdir, "corvid_no_such_fixture_dir_#{Process.pid}_#{rand(10_000)}")
    adapter = Corvid::Claims::Adapters::Fixture.new(vault: @vault, dir: missing)

    Corvid::TenantContext.with_tenant(TENANT) do
      assert_raises(ArgumentError) { adapter.fetch_inbound_claims(since: nil) }
    end
  end

  def test_empty_patient_hash_raises_malformed_claim
    assert_malformed_fixture(
      filename: "empty_patient.yml",
      mutate: ->(body) { body["patient"] = {} }
    )
  end

  def test_impossible_received_on_date_raises_malformed_claim
    raw = <<~YAML
      received_on: 2001-02-30
      claim_type: professional
      control_number: #{FIXTURE_CONTROL}
      patient:
        name: #{FIXTURE_NAME}
        date_of_birth: #{FIXTURE_DOB}
        member_id: #{FIXTURE_MEMBER}
      lines:
        - line_number: 1
          procedure_code: "99213"
          modifiers: []
          units: 1
          service_date_from: #{RECEIVED_ON.iso8601}
          service_date_to: #{RECEIVED_ON.iso8601}
          billed_cents: 12500
          currency: USD
    YAML
    dir = write_raw_fixture_dir("impossible_date.yml" => raw)
    assert_malformed_fetch(dir, /impossible_date\.yml/)
  end

  def test_bill_type_and_drg_carried_through_when_present
    body = minimal_claim_yaml(received_on: RECEIVED_ON)
    body["bill_type"] = "0131"
    body["drg"] = "470"
    dir = write_fixture_dir([ { filename: "inst.yml", body: body } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      claim = adapter.fetch_inbound_claims(since: nil).first
      assert_equal "0131", claim.bill_type
      assert_equal "470", claim.drg
    end
  end

  def test_absent_bill_type_and_drg_default_nil
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      claim = adapter.fetch_inbound_claims(since: nil).first
      assert_nil claim.bill_type
      assert_nil claim.drg
    end
  end

  def test_place_of_service_carried_through_when_present
    body = minimal_claim_yaml(received_on: RECEIVED_ON)
    body["lines"].first["place_of_service"] = "11"
    dir = write_fixture_dir([ { filename: "pos.yml", body: body } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      line = adapter.fetch_inbound_claims(since: nil).first.lines.first
      assert_equal "11", line.place_of_service
    end
  end

  def test_decimal_units_in_yaml_convert_to_big_decimal
    body = minimal_claim_yaml(received_on: RECEIVED_ON)
    body["lines"].first["units"] = 1.5
    dir = write_fixture_dir([ { filename: "units_decimal.yml", body: body } ])
    adapter = fixture_adapter_for(dir)

    Corvid::TenantContext.with_tenant(TENANT) do
      units = adapter.fetch_inbound_claims(since: nil).first.lines.first.units
      assert_kind_of BigDecimal, units
      assert_equal BigDecimal("1.5"), units
    end
  end

  def test_malformed_procedure_code_shape_raises_without_fixture_leak
    assert_malformed_fixture(
      filename: "bad_procedure.yml",
      mutate: ->(body) { body["lines"].first["procedure_code"] = FIXTURE_NAME }
    )
  end

  def test_malformed_negative_billed_cents_raises_without_fixture_leak
    assert_malformed_fixture(
      filename: "negative_billed.yml",
      mutate: ->(body) { body["lines"].first["billed_cents"] = -1 }
    )
  end

  def test_malformed_non_positive_line_number_raises_without_fixture_leak
    assert_malformed_fixture(
      filename: "line_zero.yml",
      mutate: ->(body) { body["lines"].first["line_number"] = 0 }
    )
  end

  def test_subscriber_store_blob_uses_subscriber_identity_kind
    body = minimal_claim_yaml(received_on: RECEIVED_ON)
    body["subscriber"] = subscriber_demographics_hash
    dir = write_fixture_dir([ { filename: "sub_kind.yml", body: body } ])
    adapter = fixture_adapter_for(dir)
    calls = track_store_blob_calls

    Corvid::TenantContext.with_tenant(TENANT) do
      adapter.fetch_inbound_claims(since: nil)
    end

    subscriber_calls = calls.select { |call| call[:kind] == :subscriber_identity }
    assert_equal 1, subscriber_calls.size
  end

  def test_vault_resolve_patient_failure_raises_adapter_error_without_fixture_leak
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)
    @vault.define_singleton_method(:resolve_patient) do |_demographics|
      raise StandardError, FIXTURE_MEMBER
    end

    Corvid::TenantContext.with_tenant(TENANT) do
      error = assert_raises(Corvid::AdapterError) do
        adapter.fetch_inbound_claims(since: nil)
      end
      assert_error_bears_no_fixture_leak(error)
    end
  end

  def test_vault_resolve_patient_failure_never_yields_unmatched_patient
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)
    @vault.define_singleton_method(:resolve_patient) do |_demographics|
      raise StandardError, "vault outage"
    end

    Corvid::TenantContext.with_tenant(TENANT) do
      assert_raises(Corvid::AdapterError) { adapter.fetch_inbound_claims(since: nil) }
    end
  end

  def test_vault_store_blob_failure_raises_adapter_error_without_fixture_leak
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)
    @vault.define_singleton_method(:store_blob) do |**|
      raise StandardError, FIXTURE_CONTROL
    end

    Corvid::TenantContext.with_tenant(TENANT) do
      error = assert_raises(Corvid::AdapterError) do
        adapter.fetch_inbound_claims(since: nil)
      end
      assert_error_bears_no_fixture_leak(error)
    end
  end

  def test_vault_unsupported_operation_propagates_unchanged
    dir = write_fixture_dir([ { filename: "one.yml", received_on: RECEIVED_ON } ])
    adapter = fixture_adapter_for(dir)
    vault_error = Corvid::Adapters::UnsupportedOperation.new(
      "vault store_blob unavailable",
      port: :vault,
      operation: :store_blob
    )
    @vault.define_singleton_method(:store_blob) { |**| raise vault_error }

    Corvid::TenantContext.with_tenant(TENANT) do
      error = assert_raises(Corvid::Adapters::UnsupportedOperation) do
        adapter.fetch_inbound_claims(since: nil)
      end
      assert_same vault_error, error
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

  def test_send_acknowledgment_raises_unsupported_operation
    Corvid::TenantContext.with_tenant(TENANT) do
      error = assert_raises(Corvid::Adapters::UnsupportedOperation) do
        @adapter.send_acknowledgment(Object.new, :accepted)
      end
      assert_equal :claims_intake, error.port
      assert_equal :send_acknowledgment, error.operation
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

  def patient_demographics_hash
    {
      "name" => FIXTURE_NAME,
      "date_of_birth" => FIXTURE_DOB,
      "member_id" => FIXTURE_MEMBER
    }
  end

  def subscriber_demographics_hash
    {
      "name" => FIXTURE_SUBSCRIBER_NAME,
      "date_of_birth" => FIXTURE_SUBSCRIBER_DOB,
      "member_id" => FIXTURE_SUBSCRIBER_MEMBER
    }
  end

  def minimal_claim_yaml(received_on:)
    {
      "received_on" => received_on.iso8601,
      "claim_type" => "professional",
      "control_number" => FIXTURE_CONTROL,
      "patient" => patient_demographics_hash,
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
        received_on = spec[:received_on]
        body = spec[:body] || minimal_claim_yaml(received_on: received_on == :omit ? RECEIVED_ON : received_on)
        body = spec[:mutate].call(body) if spec[:mutate]
        body.delete("received_on") if received_on == :omit
        File.write(File.join(dir, spec[:filename]), body.to_yaml)
      end
      persist_fixture_dir(dir)
    end
    @persistent_dir
  end

  def write_raw_fixture_dir(filename_to_body)
    Dir.mktmpdir("inbound_claim_fixtures") do |dir|
      filename_to_body.each do |filename, body|
        File.write(File.join(dir, filename), body)
      end
      persist_fixture_dir(dir)
    end
    @persistent_dir
  end

  def persist_fixture_dir(dir)
    @persistent_dir = File.join(Dir.tmpdir, "corvid_claim_fixture_#{Process.pid}_#{rand(10_000)}")
    FileUtils.rm_rf(@persistent_dir)
    FileUtils.cp_r(dir, @persistent_dir)
  end

  def track_store_blob_calls
    calls = []
    original = @vault.method(:store_blob)
    @vault.define_singleton_method(:store_blob) do |**kwargs|
      calls << kwargs
      original.call(**kwargs)
    end
    calls
  end

  def assert_malformed_fixture(filename:, mutate:)
    body = minimal_claim_yaml(received_on: RECEIVED_ON)
    mutate.call(body)
    dir = write_fixture_dir([ { filename: filename, body: body } ])
    assert_malformed_fetch(dir, /#{Regexp.escape(filename)}/)
  end

  def assert_malformed_fetch(dir, filename_pattern)
    adapter = fixture_adapter_for(dir)
    Corvid::TenantContext.with_tenant(TENANT) do
      error = assert_raises(Corvid::Claims::Adapters::Fixture::MalformedClaim) do
        adapter.fetch_inbound_claims(since: nil)
      end
      assert_match filename_pattern, error.message
      assert_error_bears_no_fixture_leak(error)
    end
  end

  def assert_error_bears_no_fixture_leak(error)
    texts = []
    cursor = error
    while cursor
      texts << cursor.message
      texts << cursor.full_message
      cursor = cursor.cause
    end
    FORBIDDEN_FRAGMENTS.each do |fragment|
      texts.each { |text| refute_includes text.to_s, fragment }
    end
  end

  def refute_forbidden_values_present(value)
    strings, visited_control = collect_strings(value)
    refute_nil visited_control, "PHI walker must reach claim_control_token on the normalized claim"
    blob = strings.join("\n")
    FORBIDDEN_FRAGMENTS.each do |fragment|
      refute_includes blob, fragment, "normalized claim must not carry fixture identifying data"
    end
  end

  def collect_strings(value, out = [], visited_control_token = nil)
    case value
    when String
      out << value
    when Symbol
      out << value.to_s unless value == :unmatched
    when Array
      value.each do |element|
        out, visited_control_token = collect_strings(element, out, visited_control_token)
      end
    when Hash
      value.each_value do |element|
        out, visited_control_token = collect_strings(element, out, visited_control_token)
      end
    when Integer, Float, TrueClass, FalseClass, NilClass, Date, Time, DateTime
      # structured scalars; normalized claims must not surface fixture DOB strings here
    when Money
      out, visited_control_token = collect_strings(value.cents, out, visited_control_token)
      out, visited_control_token = collect_strings(value.currency.to_s, out, visited_control_token)
    else
      if value.respond_to?(:to_h) && !value.is_a?(Exception)
        if value.respond_to?(:claim_control_token)
          token = value.claim_control_token
          visited_control_token = token if token.is_a?(String)
        end
        out, visited_control_token = collect_strings(value.to_h, out, visited_control_token)
      else
        flunk("collect_strings cannot walk #{value.class}")
      end
    end
    [ out, visited_control_token ]
  end
end
