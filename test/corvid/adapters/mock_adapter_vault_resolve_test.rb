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
end
