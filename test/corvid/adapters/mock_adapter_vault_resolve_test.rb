# frozen_string_literal: true

require "minitest/autorun"
require "corvid/adapters/mock_adapter"

class Corvid::Adapters::MockAdapterVaultResolveTest < Minitest::Test
  DEMOGRAPHICS = {
    "name" => "TEST PATIENT 001",
    "date_of_birth" => "2001-03-17",
    "member_id" => "MBR-SYN-001"
  }.freeze

  def setup
    @adapter = Corvid::Adapters::MockAdapter.new
    @adapter.reset!
  end

  def test_resolve_patient_returns_registered_token_for_exact_demographics
    @adapter.register_patient_demographics("pt_01EXACTMATCH", DEMOGRAPHICS.dup)

    assert_equal "pt_01EXACTMATCH", @adapter.resolve_patient(DEMOGRAPHICS.dup)
  end

  def test_resolve_patient_is_unmatched_for_partial_or_unknown_demographics
    @adapter.register_patient_demographics("pt_01EXACTMATCH", DEMOGRAPHICS.dup)

    assert_equal :unmatched, @adapter.resolve_patient(DEMOGRAPHICS.merge("member_id" => "MBR-OTHER"))
    assert_equal :unmatched, @adapter.resolve_patient(nil)
    assert_equal :unmatched, @adapter.resolve_patient({})
  end

  def test_resolve_patient_is_unmatched_when_two_patients_share_demographics
    @adapter.register_patient_demographics("pt_01A", DEMOGRAPHICS.dup)
    @adapter.register_patient_demographics("pt_01B", DEMOGRAPHICS.dup)

    assert_equal :unmatched, @adapter.resolve_patient(DEMOGRAPHICS.dup)
  end

  def test_store_blob_returns_prefixed_token_and_fetch_text_round_trips_bytes
    token = @adapter.store_blob(kind: :source_file, bytes: "SYNTHETIC_BYTES_1257")
    assert_match(/\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/, token)
    assert_equal "SYNTHETIC_BYTES_1257", @adapter.fetch_text(token)
  end

  def test_reset_clears_demographic_registrations
    @adapter.register_patient_demographics("pt_01EXACTMATCH", DEMOGRAPHICS.dup)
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

  def test_register_patient_demographics_raises_unless_demographics_is_nonempty_hash_of_nonblank_strings
    token = "pt_01SYNTHETIC001"

    assert_raises(ArgumentError) { @adapter.register_patient_demographics(token, {}) }
    assert_raises(ArgumentError) do
      @adapter.register_patient_demographics(token, { "name" => nil, "member_id" => "MBR-1" })
    end
    assert_raises(ArgumentError) do
      @adapter.register_patient_demographics(token, { "name" => "", "member_id" => "MBR-1" })
    end
    assert_raises(ArgumentError) do
      @adapter.register_patient_demographics(token, { "name" => "   ", "member_id" => "MBR-1" })
    end
    assert_raises(ArgumentError) do
      @adapter.register_patient_demographics(token, { "name" => 12_57, "member_id" => "MBR-1" })
    end
  end

  def test_resolve_patient_is_unmatched_when_demographics_contain_nil_or_blank_values
    sparse = { "name" => "TEST PATIENT BLANK", "optional_id" => "" }
    @adapter.register_patient_demographics("pt_01BLANKFIELD", sparse.dup)

    assert_equal :unmatched, @adapter.resolve_patient(sparse.dup)
    assert_equal :unmatched, @adapter.resolve_patient({ "name" => "TEST PATIENT BLANK", "optional_id" => nil })
    assert_equal :unmatched, @adapter.resolve_patient({ "name" => "TEST PATIENT BLANK", "optional_id" => "   " })
  end
end
