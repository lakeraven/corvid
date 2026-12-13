# frozen_string_literal: true

require "minitest/autorun"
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
      refute ClaimStatus.claim_identifier?(blank), blank.inspect
      error = assert_raises(ArgumentError) { status(claim_identifier: blank) }
      assert_equal ClaimStatus::INVALID_CLAIM_IDENTIFIER, error.message
    end
  end

  def test_an_identifier_with_an_invalid_encoding_is_refused_without_raising_another_error
    refute ClaimStatus.claim_identifier?((+"CLM-\xFF").force_encoding(Encoding::UTF_8))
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

  private

  def status(**overrides)
    ClaimStatus.new(claim_identifier: "CLM-SYN-RULES", category: :pending, category_code: "P1",
                    status_code: "20", as_of: FIXED_CLOCK.call, **overrides)
  end
end
