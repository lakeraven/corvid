# frozen_string_literal: true

require "minitest/autorun"
require "corvid/adapters/mock_adapter"

class Corvid::Adapters::MockAdapterVaultResolveTest < Minitest::Test
  DEMOGRAPHICS = {
    "name" => "TEST PATIENT 001",
    "date_of_birth" => "2001-03-17",
    "member_id" => "MBR-SYN-001"
  }.freeze

  PT_EXACTMATCH = "pt_01EXACTMATCH00000000000001"
  PT_A = "pt_01SYNTHET1CA00000000000001"
  PT_B = "pt_01SYNTHET1CB00000000000001"
  PT_SYNTHETIC = "pt_01SYNTHET1C000000000000001"
  PT_BLANKFIELD = "pt_01EMTYF1E1D000000000000001"
  SF_TOKEN = "sf_01SYNTHET1C000000000000001"
  VAULT_ULID_TOKEN = /\A[a-z]{2,4}_[0-9A-HJKMNP-TV-Z]{26}\z/

  def setup
    @adapter = Corvid::Adapters::MockAdapter.new
    @adapter.reset!
  end

  def test_resolve_patient_returns_registered_token_for_exact_demographics
    @adapter.register_patient_demographics(PT_EXACTMATCH, DEMOGRAPHICS.dup)

    assert_equal PT_EXACTMATCH, @adapter.resolve_patient(DEMOGRAPHICS.dup)
  end

  def test_resolve_patient_is_unmatched_for_partial_or_unknown_demographics
    @adapter.register_patient_demographics(PT_EXACTMATCH, DEMOGRAPHICS.dup)

    assert_equal :unmatched, @adapter.resolve_patient(DEMOGRAPHICS.merge("member_id" => "MBR-OTHER"))
    assert_equal :unmatched, @adapter.resolve_patient(nil)
    assert_equal :unmatched, @adapter.resolve_patient({})
  end

  def test_resolve_patient_is_unmatched_when_two_patients_share_demographics
    @adapter.register_patient_demographics(PT_A, DEMOGRAPHICS.dup)
    @adapter.register_patient_demographics(PT_B, DEMOGRAPHICS.dup)

    assert_equal :unmatched, @adapter.resolve_patient(DEMOGRAPHICS.dup)
  end

  def test_store_blob_returns_prefixed_token_and_fetch_text_round_trips_bytes
    token = @adapter.store_blob(kind: :source_file, bytes: "SYNTHETIC_BYTES_1257")
    assert_match(VAULT_ULID_TOKEN, token)
    assert_equal "SYNTHETIC_BYTES_1257", @adapter.fetch_text(token)
  end

  def test_reset_clears_demographic_registrations
    @adapter.register_patient_demographics(PT_EXACTMATCH, DEMOGRAPHICS.dup)
    @adapter.reset!

    assert_equal :unmatched, @adapter.resolve_patient(DEMOGRAPHICS.dup)
  end

  def test_store_blob_raises_for_nil_empty_or_non_string_bytes
    assert_raises(ArgumentError) { @adapter.store_blob(kind: :source_file, bytes: nil) }
    assert_raises(ArgumentError) { @adapter.store_blob(kind: :source_file, bytes: "") }
    assert_raises(ArgumentError) { @adapter.store_blob(kind: :source_file, bytes: 12_57) }
  end

  def test_store_blob_raises_for_nil_or_blank_kind
    assert_raises(ArgumentError) { @adapter.store_blob(kind: nil, bytes: "SYNTHETIC_BYTES") }
    assert_raises(ArgumentError) { @adapter.store_blob(kind: "", bytes: "SYNTHETIC_BYTES") }
    assert_raises(ArgumentError) { @adapter.store_blob(kind: "   ", bytes: "SYNTHETIC_BYTES") }
  end

  def test_store_blob_raises_when_kind_is_not_symbol_or_non_blank_string
    assert_raises(ArgumentError) { @adapter.store_blob(kind: 5, bytes: "SYNTHETIC_BYTES") }
  end

  def test_store_blob_keeps_a_copy_of_bytes_so_caller_mutation_does_not_change_fetch_text
    bytes = +"SYNTHETIC_MUTABLE_1257"
    token = @adapter.store_blob(kind: :source_file, bytes: bytes)
    bytes << "_MUTATED"

    assert_equal "SYNTHETIC_MUTABLE_1257", @adapter.fetch_text(token)
  end

  def test_register_patient_demographics_raises_for_non_vault_token_without_echoing
    assert_raises(ArgumentError) { @adapter.register_patient_demographics(nil, DEMOGRAPHICS.dup) }
    assert_raises(ArgumentError) { @adapter.register_patient_demographics("", DEMOGRAPHICS.dup) }

    rejected = "not a token"
    error = assert_raises(ArgumentError) { @adapter.register_patient_demographics(rejected, DEMOGRAPHICS.dup) }
    refute_includes error.message, rejected
  end

  def test_register_patient_demographics_rejects_well_formed_non_pt_vault_token_without_echoing
    error = assert_raises(ArgumentError) { @adapter.register_patient_demographics(SF_TOKEN, DEMOGRAPHICS.dup) }
    refute_includes error.message, SF_TOKEN
  end

  def test_register_patient_demographics_raises_unless_demographics_is_nonempty_hash_of_nonblank_strings
    assert_raises(ArgumentError) { @adapter.register_patient_demographics(PT_SYNTHETIC, {}) }
    assert_raises(ArgumentError) do
      @adapter.register_patient_demographics(PT_SYNTHETIC, { "name" => nil, "member_id" => "MBR-1" })
    end
    assert_raises(ArgumentError) do
      @adapter.register_patient_demographics(PT_SYNTHETIC, { "name" => "", "member_id" => "MBR-1" })
    end
    assert_raises(ArgumentError) do
      @adapter.register_patient_demographics(PT_SYNTHETIC, { "name" => "   ", "member_id" => "MBR-1" })
    end
    assert_raises(ArgumentError) do
      @adapter.register_patient_demographics(PT_SYNTHETIC, { "name" => 12_57, "member_id" => "MBR-1" })
    end
  end

  def test_resolve_patient_is_unmatched_when_demographics_contain_nil_or_blank_values
    @adapter.register_patient_demographics(PT_BLANKFIELD, DEMOGRAPHICS.dup)

    assert_equal :unmatched, @adapter.resolve_patient(DEMOGRAPHICS.merge("member_id" => nil))
    assert_equal :unmatched, @adapter.resolve_patient(DEMOGRAPHICS.merge("member_id" => ""))
    assert_equal :unmatched, @adapter.resolve_patient(DEMOGRAPHICS.merge("member_id" => "   "))
  end
end
