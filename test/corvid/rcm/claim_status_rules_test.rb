# frozen_string_literal: true

require "minitest/autorun"
require "tempfile"
require "yaml"
require "corvid/rcm"

# Supplementary checks for #740: the conflict table is data, the remaining
# blank-looking characters are refused, and odd code types fail closed.
class Corvid::Rcm::ClaimStatusRulesTest < Minitest::Test
  ClaimStatus = Corvid::Rcm::ClaimStatus
  FIXED_CLOCK = -> { Time.utc(2026, 9, 1, 12, 0, 0) }

  def test_the_conflicting_status_codes_live_in_a_data_table_keyed_by_category
    table = YAML.safe_load_file(ClaimStatus::CONFLICT_TABLE_PATH)

    assert_equal [ "585" ], table.fetch("finalized_paid")
    assert_equal [ "65" ], table.fetch("finalized_denied")
  end

  def test_hangul_fillers_alone_are_blank_identifiers
    [ "ᅟ", "ᅠ", "ﾠ", "ᅟᅠﾠ⁠" ].each do |blank|
      refute ClaimStatus.non_blank_string?(blank), blank.inspect
      error = assert_raises(ArgumentError) { status(claim_identifier: blank) }
      assert_equal ClaimStatus::INVALID_CLAIM_IDENTIFIER, error.message
    end
  end

  def test_an_identifier_with_an_invalid_encoding_is_refused_without_raising_another_error
    refute ClaimStatus.non_blank_string?((+"CLM-\xFF").force_encoding(Encoding::UTF_8))
  end

  def test_the_fixture_uses_the_same_blank_rule
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: FIXED_CLOCK)

    error = assert_raises(ArgumentError) { client.check_claim_status("ﾠ") }
    assert_equal ClaimStatus::INVALID_CLAIM_IDENTIFIER, error.message
  end

  def test_a_status_code_that_is_not_a_string_is_undetermined_and_refused_on_construction
    assert_equal :undetermined, ClaimStatus.category_for("F1", 585)
    assert_equal :undetermined, ClaimStatus.category_for("F2", :"65")

    error = assert_raises(ArgumentError) { status(category: :undetermined, category_code: "F1", status_code: 585) }
    assert_equal ClaimStatus::INVALID_STATUS_CODE, error.message
  end

  def test_with_reruns_the_identifier_check
    error = assert_raises(ArgumentError) { status.with(claim_identifier: "ㅤ") }

    assert_equal ClaimStatus::INVALID_CLAIM_IDENTIFIER, error.message
  end

  def test_the_shipped_conflict_codes_are_canonical_status_codes
    YAML.safe_load_file(ClaimStatus::CONFLICT_TABLE_PATH).each_value do |codes|
      codes.each { |code| assert ClaimStatus.canonical_status_code?(code), code }
    end
  end

  def test_a_yaml_table_with_a_repeated_key_is_refused_without_naming_it
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write("SYN-KEY-1: a\nnested:\n  x: 1\n  x: 2\n")
      file.flush

      error = assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(file.path) }
      assert_equal Corvid::Rcm::YamlTable::DUPLICATE_KEY, error.message
    end
  end

  def test_a_string_key_is_refused_with_a_fixed_message
    error = assert_raises(ArgumentError) { status.with("raw_reference" => "REF-SYN") }

    assert_equal ClaimStatus::INVALID_MEMBER_KEY, error.message
  end

  def test_an_unknown_symbol_key_is_refused
    assert_raises(ArgumentError) { status(paid: true) }
  end

  def test_yaml_table_refuses_a_quoted_merge_key_an_anchor_and_a_bare_document_marker
    [ "\"<<\": {F2: finalized_paid}\n", "a: &x {b: 1}\nc: *x\n", "---\n" ].each do |text|
      Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
        file.write(text)
        file.flush

        assert_raises(ArgumentError, text) { Corvid::Rcm::YamlTable.load_file(file.path) }
      end
    end
  end

  def test_as_of_keeps_its_offset_in_the_frozen_copy
    reading = Time.new(2026, 9, 1, 12, 0, 0, "+05:00")

    stored = status(as_of: reading).as_of
    refute_same reading, stored
    assert_equal reading, stored
    assert_equal 18_000, stored.utc_offset
  end

  def test_a_code_string_with_a_lying_hash_cannot_borrow_a_paid_code
    code = +"Z9"
    target = "F1"
    code.define_singleton_method(:hash) { target.hash }
    code.define_singleton_method(:eql?) { |_other| true }
    code.define_singleton_method(:==) { |_other| true }

    assert_equal :undetermined, ClaimStatus.category_for(code, "65")
  end

  def test_a_real_bigdecimal_is_still_checked_for_sign_and_scale
    assert_raises(ArgumentError) do
      status(category: :finalized_paid, category_code: "F1", status_code: "65", paid_amount: BigDecimal("-1.00"))
    end
    paid = status(category: :finalized_paid, category_code: "F1", status_code: "65", paid_amount: BigDecimal("0"))
    assert_equal BigDecimal("0"), paid.paid_amount
  end

  def test_a_status_is_frozen
    assert status.frozen?
  end

  private

  def status(**overrides)
    ClaimStatus.new(claim_identifier: "CLM-SYN-RULES", category: :pending, category_code: "P1",
                    status_code: "20", as_of: FIXED_CLOCK.call, **overrides)
  end
end
