# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "tempfile"
require "yaml"
require "corvid/rcm"

# Typed 277 claim status (#740): category mapping from STC01-1, the ClaimStatus
# value object, and standalone loading of the mapping table.
class Corvid::Rcm::ClaimStatusTest < Minitest::Test
  VALID_CATEGORIES = %i[
    acknowledged pending finalized_paid finalized_denied rejected not_found undetermined
  ].freeze

  INVALID_CLAIM_IDENTIFIER_MESSAGE = "claim_identifier must be a non-blank String"
  PAID_DATE_NOT_ALLOWED_MESSAGE = "paid_date is only allowed for category finalized_paid"
  PAID_AMOUNT_NOT_ALLOWED_MESSAGE = "paid_amount is only allowed for category finalized_paid"
  SYNTHETIC_PAID_AMOUNT = BigDecimal("125.40")
  SYNTHETIC_PAID_DATE = Date.new(2026, 8, 15)

  NON_FINALIZED_PAID_CATEGORIES = [
    [ :finalized_denied, "F2" ],
    [ :rejected, "A7" ],
    [ :not_found, nil ],
    [ :acknowledged, "A1" ],
    [ :pending, "P1" ],
    [ :undetermined, "F0" ]
  ].freeze
  INVALID_AS_OF_MESSAGE = "as_of must be nil or a Time"
  INVALID_FINALIZED_PAID_AMOUNT_MESSAGE =
    "paid_amount must be a finite non-negative BigDecimal with at most two decimal places"

  NON_FINAL_PREDICATE_CASES = [
    [ :undetermined, "F0" ],
    [ :undetermined, "E1" ],
    [ :undetermined, "Z9" ],
    [ :not_found, nil ],
    [ :acknowledged, "A1" ],
    [ :pending, "P1" ]
  ].freeze

  INVALID_FINALIZED_PAID_AMOUNTS = [
    BigDecimal("NaN"),
    BigDecimal("Infinity"),
    BigDecimal("-Infinity"),
    BigDecimal("-125.40"),
    BigDecimal("125.401")
  ].freeze

  CATEGORY_CODE_EXPECTATIONS = {
    "A0" => :acknowledged,
    "A1" => :acknowledged,
    "A2" => :acknowledged,
    "A5" => :acknowledged,
    "A3" => :rejected,
    "A6" => :rejected,
    "A7" => :rejected,
    "A8" => :rejected,
    "A4" => :undetermined,
    "P0" => :pending,
    "P1" => :pending,
    "P2" => :pending,
    "P3" => :pending,
    "P4" => :pending,
    "P5" => :pending,
    "F1" => :finalized_paid,
    "F2" => :finalized_denied,
    "F0" => :undetermined,
    "F3" => :undetermined,
    "F3F" => :undetermined,
    "F3N" => :undetermined,
    "F4" => :undetermined,
    "E0" => :undetermined,
    "E1" => :undetermined,
    "E2" => :undetermined,
    "E3" => :undetermined,
    "E4" => :undetermined
  }.freeze

  UNMAPPED_CATEGORY_CODES = [ "Z9", "A9", "F5", "", nil, "f1", " F1", "F1\n" ].freeze

  # Review round 3 (#740): codes that must not match via rstrip/chomp/prefix on F1/F2/A7.
  NORMALISATION_TRAP_CATEGORY_CODES = [
    "F1 ",
    "F1\r",
    "F1\r\n",
    "F2\n",
    "\tF2",
    "F1X",
    "F10",
    "F2Z",
    "A7 ",
    :F1
  ].freeze

  EXPECTED_MEMBERS = %i[
    claim_identifier payer_control_number category category_code status_code
    paid_amount paid_date as_of raw_reference
  ].freeze

  FIXED_AS_OF = Time.utc(2026, 9, 1, 12, 0, 0)

  # #740 rule 5: identifiers made only of whitespace or invisible characters.
  UNICODE_BLANK_CLAIM_IDENTIFIERS = {
    "empty_string" => "",
    "space" => " ",
    "tab_and_newline" => "\t\n",
    "no_break_space" => "\u00A0",
    "em_space" => "\u2003",
    "ideographic_space" => "\u3000",
    "zero_width_space" => "\u200B",
    "byte_order_mark" => "\uFEFF",
    "braille_blank" => "\u2800",
    "hangul_filler" => "\u3164",
    "mixed_blanks" => "\u00A0\u200B "
  }.freeze

  NON_STRING_CLAIM_IDENTIFIERS = [ nil, 123, :sym ].freeze

  def test_claim_status_exposes_the_issue_members_in_order
    assert_equal EXPECTED_MEMBERS, Corvid::Rcm::ClaimStatus.members
  end

  # -- category_for (277 STC01-1) ------------------------------------------

  CATEGORY_CODE_EXPECTATIONS.each do |code, expected|
    define_method("test_category_for_maps_#{code}_to_#{expected}") do
      # Amended (gate round 2): F1 and F2 only read paid/denied with a status
      # code present, so those two are looked up with a neutral canonical one.
      arguments = %w[F1 F2].include?(code) ? [ code, "20" ] : [ code ]

      assert_equal expected, Corvid::Rcm::ClaimStatus.category_for(*arguments)
    end
  end

  UNMAPPED_CATEGORY_CODES.each do |code|
    label = code.nil? ? "nil" : code.empty? ? "empty_string" : code.gsub("\n", "LF").gsub(/\W/, "_")

    define_method("test_category_for_treats_#{label}_as_undetermined") do
      assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for(code)
    end
  end

  def test_an_unmapped_category_code_is_never_paid_or_denied
    (UNMAPPED_CATEGORY_CODES + NORMALISATION_TRAP_CATEGORY_CODES).uniq.each do |code|
      category = Corvid::Rcm::ClaimStatus.category_for(code)

      refute_equal :finalized_paid, category, "unmapped #{code.inspect} must not read as paid"
      refute_equal :finalized_denied, category, "unmapped #{code.inspect} must not read as denied"
    end
  end

  def test_normalisation_trap_stc01_codes_map_to_undetermined_not_paid_or_denied
    NORMALISATION_TRAP_CATEGORY_CODES.each do |code|
      category = Corvid::Rcm::ClaimStatus.category_for(code)

      assert_equal :undetermined, category, "category_for(#{code.inspect})"
      refute_equal :finalized_paid, category, "#{code.inspect} must not read as paid"
      refute_equal :finalized_denied, category, "#{code.inspect} must not read as denied"
    end
  end

  def test_rejected_category_codes_are_never_finalized_denied
    %w[A3 A6 A7 A8].each do |code|
      refute_equal :finalized_denied, Corvid::Rcm::ClaimStatus.category_for(code)
    end
  end

  # -- YAML mapping table ----------------------------------------------------

  def test_the_category_mapping_table_lives_on_disk_and_uses_only_known_categories
    path = File.expand_path("../../../lib/corvid/rcm/data/claim_status_categories.yml", __dir__)

    assert File.file?(path), "expected claim_status_categories.yml beside other RCM data tables"

    table = YAML.safe_load_file(path)
    # :not_found is never derived from a category code, so the table may not name it.
    allowed = (VALID_CATEGORIES - [ :not_found ]).map(&:to_s)

    table.each do |code, category|
      assert_includes allowed, category.to_s,
                      "#{code.inspect} maps to #{category.inspect}, not one of #{allowed.join(', ')}"
    end
  end

  def test_category_for_loads_without_rails_or_active_record
    lib = File.expand_path("../../../lib", __dir__)
    script = <<~RUBY
      require "corvid/rcm"
      abort("ActiveRecord was loaded") if defined?(ActiveRecord::Base)
      abort("Rails was loaded") if defined?(Rails)
      category = Corvid::Rcm::ClaimStatus.category_for("F1", "65")
      abort("expected finalized_paid, got \#{category.inspect}") unless category == :finalized_paid
    RUBY

    assert system(RbConfig.ruby, "-I", lib, "-e", script),
           "ClaimStatus.category_for must work in a plain Ruby process"
  end

  def test_claim_status_file_alone_answers_category_for_without_rails_or_active_record
    lib = File.expand_path("../../../lib", __dir__)
    script = <<~RUBY
      require "corvid/rcm/claim_status"
      abort("ActiveRecord was loaded") if defined?(ActiveRecord)
      abort("Rails was loaded") if defined?(Rails)
      answers = {
        ["F1", "65"] => :finalized_paid,
        ["F2", "585"] => :finalized_denied,
        ["F1"] => :undetermined,
        ["P1"] => :pending,
        ["A4"] => :undetermined,
        ["Z9"] => :undetermined,
        ["F1", "585"] => :undetermined
      }
      answers.each do |arguments, expected|
        category = Corvid::Rcm::ClaimStatus.category_for(*arguments)
        abort("\#{arguments.inspect}: expected \#{expected.inspect}, got \#{category.inspect}") unless category == expected
      end
    RUBY

    assert system(RbConfig.ruby, "-I", lib, "-e", script),
           "requiring corvid/rcm/claim_status alone must answer category_for in a plain Ruby process"
  end

  # -- conflicting STC codes (#740 rule 3) ----------------------------------

  def test_category_for_accepts_one_or_two_arguments
    assert_equal(-2, Corvid::Rcm::ClaimStatus.method(:category_for).arity)
  end

  def test_a_paid_category_with_a_denied_charge_status_is_undetermined
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F1", "585")
  end

  def test_a_denied_category_with_a_paid_status_is_undetermined
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F2", "65")
  end

  def test_agreeing_or_neutral_status_codes_keep_the_finalized_category
    assert_equal :finalized_paid, Corvid::Rcm::ClaimStatus.category_for("F1", "65")
    assert_equal :finalized_denied, Corvid::Rcm::ClaimStatus.category_for("F2", "585")
    assert_equal :finalized_paid, Corvid::Rcm::ClaimStatus.category_for("F1", "45")
    assert_equal :finalized_denied, Corvid::Rcm::ClaimStatus.category_for("F2", "45")
  end

  def test_f4_is_undetermined_whatever_the_status_code_and_never_denied
    [ nil, "65", "585", "45", "21", "Z9" ].each do |status_code|
      category = Corvid::Rcm::ClaimStatus.category_for("F4", status_code)

      assert_equal :undetermined, category, "category_for(\"F4\", #{status_code.inspect})"
    end
  end

  def test_a_status_code_never_turns_a_non_finalized_code_into_paid_or_denied
    codes = CATEGORY_CODE_EXPECTATIONS.keys - %w[F1 F2] + UNMAPPED_CATEGORY_CODES

    codes.each do |code|
      [ "65", "585" ].each do |status_code|
        category = Corvid::Rcm::ClaimStatus.category_for(code, status_code)

        refute_equal :finalized_paid, category, "category_for(#{code.inspect}, #{status_code.inspect})"
        refute_equal :finalized_denied, category, "category_for(#{code.inspect}, #{status_code.inspect})"
      end
    end
  end

  def test_a_paid_status_with_conflicting_codes_cannot_be_constructed
    assert_fixed_refusal(category_disagrees_message,
                         category: :finalized_paid, category_code: "F1", status_code: "585",
                         paid_amount: SYNTHETIC_PAID_AMOUNT, paid_date: SYNTHETIC_PAID_DATE)
    assert_fixed_refusal(category_disagrees_message,
                         category: :finalized_paid, category_code: "F1", status_code: "585")
  end

  def test_a_denied_status_with_conflicting_codes_cannot_be_constructed
    assert_fixed_refusal(category_disagrees_message,
                         category: :finalized_denied, category_code: "F2", status_code: "65")
  end

  def test_conflicting_codes_construct_as_undetermined_with_no_paid_amount
    paid_conflict = valid_status(category: :undetermined, category_code: "F1", status_code: "585")
    denied_conflict = valid_status(category: :undetermined, category_code: "F2", status_code: "65")

    [ paid_conflict, denied_conflict ].each do |status|
      assert_equal :undetermined, status.category
      assert_nil status.paid_amount
      assert_nil status.paid_date
      refute status.paid?
      refute status.denied?
      refute status.final?
    end
    assert_equal "F1", paid_conflict.category_code
    assert_equal "585", paid_conflict.status_code
  end

  def test_conflicting_codes_as_undetermined_still_refuse_a_paid_amount
    assert_fixed_refusal(PAID_AMOUNT_NOT_ALLOWED_MESSAGE,
                         category: :undetermined, category_code: "F1", status_code: "585",
                         paid_amount: SYNTHETIC_PAID_AMOUNT)
  end

  # -- Data#with never skips validation (#740 rule 4) ------------------------

  def test_with_on_a_pending_status_cannot_add_a_paid_amount
    assert_raises(ArgumentError) { valid_status.with(paid_amount: BigDecimal("1.00")) }
  end

  def test_with_on_a_pending_status_cannot_change_the_category_to_paid
    assert_raises(ArgumentError) { valid_status.with(category: :finalized_paid) }
  end

  def test_with_on_a_pending_status_cannot_blank_the_claim_identifier
    error = assert_raises(ArgumentError) { valid_status.with(claim_identifier: " ") }

    assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
  end

  def test_with_on_a_pending_status_cannot_set_a_float_paid_amount
    assert_raises(ArgumentError) { valid_status.with(paid_amount: 1.0) }
  end

  def test_with_on_a_paid_status_cannot_introduce_a_conflicting_status_code
    error = assert_raises(ArgumentError) { valid_paid_status.with(status_code: "585") }

    assert_equal category_disagrees_message, error.message
  end

  def test_with_on_a_paid_status_returns_a_new_valid_frozen_status
    paid = valid_paid_status
    later = Time.now

    updated = paid.with(as_of: later)

    assert_instance_of Corvid::Rcm::ClaimStatus, updated
    refute_same paid, updated
    assert updated.frozen?
    assert_equal later, updated.as_of
    assert_equal FIXED_AS_OF, paid.as_of
    assert_equal :finalized_paid, updated.category
    assert_equal SYNTHETIC_PAID_AMOUNT, updated.paid_amount
    assert_instance_of BigDecimal, updated.paid_amount
    assert updated.paid?
  end

  # -- Unicode-blank identifiers (#740 rule 5) -------------------------------

  UNICODE_BLANK_CLAIM_IDENTIFIERS.each do |label, blank|
    define_method("test_claim_identifier_made_only_of_#{label}_is_refused") do
      error = assert_raises(ArgumentError) { valid_status(claim_identifier: blank) }

      assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
      refute_includes error.message, blank unless blank.delete(" ").empty?
    end
  end

  NON_STRING_CLAIM_IDENTIFIERS.each do |bad|
    define_method("test_a_#{bad.class.name.downcase}_claim_identifier_is_refused") do
      error = assert_raises(ArgumentError) { valid_status(claim_identifier: bad) }

      assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
      refute_includes error.message, bad.to_s unless bad.nil?
    end
  end

  def test_an_identifier_with_real_characters_is_accepted_as_given
    [ "CLM-ST-PAID", " CLM-ST-PAID ", "\u00A0CLM-ST-PAID\u200B" ].each do |identifier|
      assert_equal identifier, valid_status(claim_identifier: identifier).claim_identifier
    end
  end

  # -- paid amount types (#740 rule 7) ---------------------------------------

  def test_paid_amount_refuses_float_integer_and_rational
    [ 125.40, 125, Rational(627, 5) ].each do |paid_amount|
      assert_raises(ArgumentError, "paid_amount #{paid_amount.inspect}") do
        valid_status(category: :finalized_paid, category_code: "F1", status_code: "65",
                     paid_amount: paid_amount)
      end
    end
  end

  def test_a_finalized_paid_amount_is_kept_as_a_bigdecimal
    status = valid_paid_status

    assert_instance_of BigDecimal, status.paid_amount
    assert_equal SYNTHETIC_PAID_AMOUNT, status.paid_amount
    assert_equal SYNTHETIC_PAID_DATE, status.paid_date
  end

  # -- construction validation ---------------------------------------------

  def test_raw_reference_defaults_to_nil
    status = valid_status(category: :pending, category_code: "P1")

    assert_nil status.raw_reference
  end

  def test_unknown_category_symbols_are_rejected
    error = assert_raises(ArgumentError) do
      valid_status(category: :paid, category_code: "F1")
    end

    assert_match(/unknown claim status category/i, error.message)
  end

  def test_blank_claim_identifiers_are_rejected_without_echoing_the_value
    [ nil, "", "   " ].each do |bad|
      error = assert_raises(ArgumentError) { valid_status(claim_identifier: bad) }

      assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
      refute_includes error.message, bad.to_s if bad.is_a?(String) && !bad.strip.empty?
    end
  end

  def test_paid_amount_must_be_bigdecimal_or_nil
    assert_raises(ArgumentError) do
      valid_status(category: :finalized_paid, category_code: "F1", paid_amount: 125.40)
    end
    assert_raises(ArgumentError) do
      valid_status(category: :finalized_paid, category_code: "F1", paid_amount: 125)
    end
  end

  def test_paid_amount_is_only_allowed_on_finalized_paid
    assert_raises(ArgumentError) do
      valid_status(category: :pending, category_code: "P1", paid_amount: BigDecimal("1.00"))
    end
  end

  def test_category_must_agree_with_category_for_except_not_found_may_use_nil_code
    error = assert_raises(ArgumentError) do
      valid_status(category: :finalized_paid, category_code: "F2")
    end

    assert_match(/category/i, error.message)

    not_found = valid_status(category: :not_found, category_code: nil, status_code: nil)

    assert not_found.category == :not_found
    assert_nil not_found.category_code
  end

  def test_finalized_paid_rejects_stc01_code_with_carriage_return
    error = assert_raises(ArgumentError) do
      Corvid::Rcm::ClaimStatus.new(
        claim_identifier: "CLM-X",
        payer_control_number: nil,
        category: :finalized_paid,
        category_code: "F1\r",
        status_code: "20",
        paid_amount: nil,
        paid_date: nil,
        as_of: FIXED_AS_OF
      )
    end

    assert_equal category_disagrees_message, error.message
  end

  def test_finalized_denied_rejects_stc01_code_with_line_feed
    error = assert_raises(ArgumentError) do
      Corvid::Rcm::ClaimStatus.new(
        claim_identifier: "CLM-X",
        payer_control_number: nil,
        category: :finalized_denied,
        category_code: "F2\n",
        status_code: "20",
        paid_amount: nil,
        paid_date: nil,
        as_of: FIXED_AS_OF
      )
    end

    assert_equal category_disagrees_message, error.message
  end

  # -- predicate helpers -----------------------------------------------------

  def test_paid_denied_rejected_and_pending_helpers
    paid = valid_status(category: :finalized_paid, category_code: "F1",
                        paid_amount: BigDecimal("10.00"))
    denied = valid_status(category: :finalized_denied, category_code: "F2")
    rejected = valid_status(category: :rejected, category_code: "A7")
    pending = valid_status(category: :pending, category_code: "P1")

    assert paid.paid?
    refute paid.denied?
    refute paid.rejected?
    refute paid.pending?
    assert paid.final?

    refute denied.paid?
    assert denied.denied?
    refute denied.rejected?
    refute denied.pending?
    assert denied.final?

    refute rejected.paid?
    refute rejected.denied?, "rejected is front-end intake, not an adjudicated denial"
    assert rejected.rejected?
    refute rejected.pending?
    refute rejected.final?

    refute pending.paid?
    refute pending.final?
    assert pending.pending?
  end

  def test_rejected_and_denied_are_never_both_true
    rejected = valid_status(category: :rejected, category_code: "A7")
    denied = valid_status(category: :finalized_denied, category_code: "F2")

    refute(rejected.rejected? && rejected.denied?)
    refute(denied.rejected? && denied.denied?)
  end

  # -- review round 1 (#740): predicates, agreement, amounts, dates, as_of ---

  def test_non_final_categories_never_read_as_paid_denied_final_or_rejected
    NON_FINAL_PREDICATE_CASES.each do |category, category_code|
      status = valid_status(
        claim_identifier: "CLM-SYN-PRED",
        category: category,
        category_code: category_code,
        status_code: category == :not_found ? nil : "20"
      )

      refute status.paid?, "#{category} must not be paid"
      refute status.denied?, "#{category} must not be denied"
      refute status.final?, "#{category} must not be final"
      refute status.rejected?, "#{category} must not be rejected"
    end
  end

  def test_finalized_categories_require_a_category_code_that_agrees
    assert_fixed_refusal(category_disagrees_message,
                         category: :finalized_paid, category_code: nil)
    assert_fixed_refusal(category_disagrees_message,
                         category: :finalized_denied, category_code: nil)
  end

  # Amended (#740 rule 1): A4 no longer reads as :not_found. :not_found is
  # never derived from a category code, so it is valid only with no code.
  def test_not_found_may_use_a_nil_code_only_never_a4_or_any_other_code
    assert_fixed_refusal(category_disagrees_message,
                         category: :not_found, category_code: "F2", status_code: "585")
    assert_fixed_refusal(category_disagrees_message,
                         category: :not_found, category_code: "A4", status_code: "21")

    not_found_nil = valid_status(category: :not_found, category_code: nil, status_code: nil)

    assert_equal :not_found, not_found_nil.category
    assert_nil not_found_nil.category_code
  end

  CATEGORY_CODE_EXPECTATIONS.each_key do |code|
    define_method("test_not_found_is_refused_with_category_code_#{code}") do
      assert_fixed_refusal(category_disagrees_message,
                           category: :not_found, category_code: code, status_code: nil)
    end
  end

  def test_not_found_is_refused_with_an_unmapped_category_code
    assert_fixed_refusal(category_disagrees_message,
                         category: :not_found, category_code: "Z9", status_code: nil)
  end

  def test_not_found_with_no_codes_at_all_is_valid_and_carries_no_payment
    status = valid_status(category: :not_found, category_code: nil, status_code: nil)

    assert_equal :not_found, status.category
    assert_nil status.category_code
    assert_nil status.status_code
    assert_nil status.paid_amount
    assert_nil status.paid_date
    refute status.paid?
    refute status.denied?
    refute status.final?
  end

  def test_a4_is_undetermined_and_never_not_found
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("A4")
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("A4", "21")

    status = valid_status(category: :undetermined, category_code: "A4", status_code: "21")

    assert_equal :undetermined, status.category
    assert_equal "A4", status.category_code
  end

  def test_not_found_is_never_derived_from_any_pair_of_codes
    codes = CATEGORY_CODE_EXPECTATIONS.keys + UNMAPPED_CATEGORY_CODES + NORMALISATION_TRAP_CATEGORY_CODES

    codes.each do |code|
      [ nil, "21", "65", "585" ].each do |status_code|
        refute_equal :not_found, Corvid::Rcm::ClaimStatus.category_for(code, status_code),
                     "category_for(#{code.inspect}, #{status_code.inspect})"
      end
    end
  end

  def test_finalized_paid_rejects_non_finite_negative_or_over_precise_amounts
    INVALID_FINALIZED_PAID_AMOUNTS.each do |paid_amount|
      assert_fixed_refusal(INVALID_FINALIZED_PAID_AMOUNT_MESSAGE,
                           category: :finalized_paid,
                           category_code: "F1",
                           paid_amount: paid_amount)
    end
  end

  def test_finalized_paid_allows_zero_and_one_decimal_place_amounts
    zero = valid_status(category: :finalized_paid, category_code: "F1",
                        paid_amount: BigDecimal("0"))
    fractional = valid_status(category: :finalized_paid, category_code: "F1",
                              paid_amount: BigDecimal("125.4"))

    assert_equal BigDecimal("0"), zero.paid_amount
    assert_equal BigDecimal("125.4"), fractional.paid_amount
  end

  def test_paid_date_is_only_allowed_on_finalized_paid
    paid_date = Date.new(2026, 8, 15)

    assert_fixed_refusal(PAID_DATE_NOT_ALLOWED_MESSAGE,
                         category: :finalized_denied, category_code: "F2", paid_date: paid_date)
    assert_fixed_refusal(PAID_DATE_NOT_ALLOWED_MESSAGE,
                         category: :pending, category_code: "P1", paid_date: paid_date)
  end

  def test_as_of_must_be_nil_or_a_time
    assert_fixed_refusal(INVALID_AS_OF_MESSAGE, as_of: "yesterday")
    assert_fixed_refusal(INVALID_AS_OF_MESSAGE, as_of: Date.new(2026, 9, 1))

    assert_nil valid_status(as_of: nil).as_of
    assert_equal FIXED_AS_OF, valid_status(as_of: FIXED_AS_OF).as_of
  end

  # -- review round 2 (#740): paid fields, string copies ---------------------

  NON_FINALIZED_PAID_CATEGORIES.each do |category, category_code|
    define_method("test_paid_amount_is_rejected_for_#{category}") do
      assert_fixed_refusal(
        PAID_AMOUNT_NOT_ALLOWED_MESSAGE,
        category: category,
        category_code: category_code,
        status_code: category == :not_found ? nil : "20",
        paid_amount: SYNTHETIC_PAID_AMOUNT
      )
    end
  end

  NON_FINALIZED_PAID_CATEGORIES.each do |category, category_code|
    define_method("test_paid_date_is_rejected_for_#{category}") do
      assert_fixed_refusal(
        PAID_DATE_NOT_ALLOWED_MESSAGE,
        category: category,
        category_code: category_code,
        status_code: category == :not_found ? nil : "20",
        paid_date: SYNTHETIC_PAID_DATE
      )
    end
  end

  def test_string_fields_keep_a_frozen_copy_immune_to_caller_mutation
    category_code = +"F1"
    status_code = +"65"
    claim_identifier = +"CLM-SYN-FROZEN"
    payer_control_number = +"PCN-SYN-740"

    status = valid_status(
      claim_identifier: claim_identifier,
      payer_control_number: payer_control_number,
      category: :finalized_paid,
      category_code: category_code,
      status_code: status_code,
      paid_amount: SYNTHETIC_PAID_AMOUNT,
      paid_date: SYNTHETIC_PAID_DATE
    )

    category_code.replace("Z9")
    status_code.replace("00")
    claim_identifier.replace("MUTATED")
    payer_control_number.replace("MUTATED")

    assert_equal "F1", status.category_code
    assert status.category_code.frozen?
    assert status.paid?
    assert_equal :finalized_paid,
                 Corvid::Rcm::ClaimStatus.category_for(status.category_code, status.status_code)

    assert_equal "CLM-SYN-FROZEN", status.claim_identifier
    assert status.claim_identifier.frozen?
  end

  def test_the_shipped_category_table_has_one_paid_code_and_one_denied_code
    path = File.expand_path("../../../lib/corvid/rcm/data/claim_status_categories.yml", __dir__)
    table = YAML.safe_load_file(path)

    # Amended (#740 rule 1): no code maps to not_found, and A4 is undetermined
    # (listed as such, or left out and so unmapped).
    assert_empty table.select { |_code, category| category.to_s == "not_found" }.keys
    assert_includes [ nil, "undetermined" ], table["A4"]

    paid = table.select { |_code, category| category == "finalized_paid" }.keys
    denied = table.select { |_code, category| category == "finalized_denied" }.keys

    assert_equal [ "F1" ], paid
    assert_equal [ "F2" ], denied
  end

  # -- clearinghouse base (typed seam, not the adapter hash) ---------------

  def test_the_clearinghouse_client_base_refuses_untyped_status_checks
    bare = Corvid::Rcm::ClearinghouseClient.new

    assert_raises(NotImplementedError) { bare.check_claim_status("CLM-1") }
  end

  def test_adapters_base_still_refuses_check_claim_status_in_plain_ruby
    lib = File.expand_path("../../../lib", __dir__)
    script = <<~RUBY
      require "corvid/adapters/base"
      abort("ActiveRecord was loaded") if defined?(ActiveRecord::Base)
      abort("Rails was loaded") if defined?(Rails)
      bare = Corvid::Adapters::Base.new
      begin
        bare.check_claim_status("CLM-1")
        abort("expected NotImplementedError")
      rescue NotImplementedError
        # expected
      end
    RUBY

    assert system(RbConfig.ruby, "-I", lib, "-e", script),
           "Adapters::Base#check_claim_status must remain unimplemented on the adapter seam"
  end

  # == gate round 1 (#740) ===================================================

  NON_CANONICAL_STATUS_CODES = {
    "trailing_space" => "585 ",
    "leading_space" => " 585",
    "leading_zero" => "0585",
    "empty_string" => "",
    "trailing_newline" => "65\n",
    "leading_tab" => "\t65",
    "fullwidth_digits" => "\uFF15\uFF18\uFF15",
    "utf_16le" => "585".encode("UTF-16LE"),
    "five_digits" => "12345",
    "letters" => "abc"
  }.freeze

  MORE_INVISIBLE_CLAIM_IDENTIFIERS = {
    "nul" => "\u0000",
    "c0_controls" => "\x01\x02",
    "delete" => "\x7F",
    "combining_grapheme_joiner" => "\u034F",
    "variation_selector_16" => "\uFE0F",
    "khmer_inherent_vowels" => "\u17B4\u17B5",
    "musical_null_notehead" => "\u{1D159}",
    "language_tag" => "\u{E0001}"
  }.freeze

  NON_STRING_OR_BLANK_REFERENCES = [ 42, [ "x" ], { a: 1 }, " ", "\u00A0" ].freeze

  # -- 1. non-Symbol keys are refused ----------------------------------------

  def test_string_keys_cannot_smuggle_a_paid_category_or_amount_past_validation
    build = lambda do
      Corvid::Rcm::ClaimStatus.new(claim_identifier: "CLM-X", category: :undetermined,
                                   "category" => :finalized_paid, "paid_amount" => 1.0e9)
    end
    result = begin
      build.call
    rescue ArgumentError
      nil
    end

    refute(result && result.category == :finalized_paid, "a String key must never yield a paid status")
    refute(result && !result.paid_amount.nil?, "a String key must never yield a paid amount")
    assert_raises(ArgumentError) { build.call }
  end

  def test_with_refuses_a_string_category_key
    result = begin
      valid_status.with("category" => :finalized_paid)
    rescue ArgumentError
      nil
    end

    refute(result && result.category == :finalized_paid, "with(String key) must never yield a paid status")
    assert_raises(ArgumentError) { valid_status.with("category" => :finalized_paid) }
  end

  def test_with_refuses_a_string_paid_amount_key
    result = begin
      valid_status.with("paid_amount" => BigDecimal("1.00"))
    rescue ArgumentError
      nil
    end

    refute(result && !result.paid_amount.nil?, "with(String key) must never yield a paid amount")
    assert_raises(ArgumentError) { valid_status.with("paid_amount" => BigDecimal("1.00")) }
  end

  # -- 2. a non-canonical status code makes the pair undetermined ------------

  NON_CANONICAL_STATUS_CODES.each do |label, status_code|
    %w[F1 F2].each do |category_code|
      define_method("test_category_for_#{category_code}_with_#{label}_status_code_is_undetermined") do
        assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for(category_code, status_code)
      end
    end
  end

  # Amended (gate round 2): an absent status code no longer keeps F1 paid.
  def test_canonical_status_codes_keep_f1_paid_and_an_absent_one_does_not
    assert_equal :finalized_paid, Corvid::Rcm::ClaimStatus.category_for("F1", "0")
    assert_equal :finalized_paid, Corvid::Rcm::ClaimStatus.category_for("F1", "65")
    assert_equal :finalized_paid, Corvid::Rcm::ClaimStatus.category_for("F1", "9999")
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F1", nil)
  end

  def test_a_non_canonical_status_code_on_a_non_finalized_code_is_undetermined
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("P1", "45 ")
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("A7", "021")
    assert_equal :pending, Corvid::Rcm::ClaimStatus.category_for("P1", "45")
  end

  def test_finalized_paid_cannot_be_constructed_with_a_non_canonical_status_code
    [ "", "585 " ].each do |status_code|
      assert_fixed_refusal(category_disagrees_message,
                           category: :finalized_paid, category_code: "F1", status_code: status_code,
                           paid_amount: SYNTHETIC_PAID_AMOUNT)
    end
  end

  def test_a_non_canonical_status_code_constructs_as_undetermined
    [ "", "585 " ].each do |status_code|
      status = valid_status(category: :undetermined, category_code: "F1", status_code: status_code)

      assert_equal :undetermined, status.category
      assert_equal status_code, status.status_code
      assert_nil status.paid_amount
      refute status.paid?
    end
  end

  # -- 3. :not_found carries no codes and no payer control number ------------

  def test_not_found_refuses_a_status_code
    error = assert_raises(ArgumentError) do
      valid_status(claim_identifier: "CLM-SYN-740", category: :not_found, category_code: nil, status_code: "65")
    end

    refute_includes error.message, "CLM-SYN-740"
  end

  def test_not_found_refuses_a_payer_control_number
    error = assert_raises(ArgumentError) do
      valid_status(claim_identifier: "CLM-SYN-740", category: :not_found, category_code: nil,
                   status_code: nil, payer_control_number: "PCN-1")
    end

    refute_includes error.message, "CLM-SYN-740"
    refute_includes error.message, "PCN-1"
  end

  # -- 6. as_of is stored as a frozen copy ------------------------------------

  def test_as_of_is_stored_as_a_frozen_copy_and_the_callers_time_is_left_alone
    time = Time.utc(2026, 9, 1)
    status = valid_status(as_of: time)

    assert status.as_of.frozen?, "as_of must be frozen"
    refute time.frozen?, "the caller's Time must not be frozen"
    assert_equal time, status.as_of
  end

  # -- 7. payer_control_number and raw_reference ------------------------------

  %i[payer_control_number raw_reference].each do |member|
    NON_STRING_OR_BLANK_REFERENCES.each_with_index do |bad, index|
      define_method("test_#{member}_refuses_bad_value_#{index}_#{bad.class.name.downcase}") do
        assert_raises(ArgumentError, "#{member}: #{bad.inspect}") { valid_status(member => bad) }
      end
    end

    define_method("test_#{member}_may_be_nil_or_a_non_blank_string_stored_frozen") do
      assert_nil valid_status(member => nil).public_send(member)

      mine = +"REF-SYN-740"
      status = valid_status(member => mine)
      mine.replace("MUTATED")

      assert_equal "REF-SYN-740", status.public_send(member)
      assert status.public_send(member).frozen?
    end
  end

  # -- 8. more invisible identifiers ------------------------------------------

  MORE_INVISIBLE_CLAIM_IDENTIFIERS.each do |label, blank|
    define_method("test_claim_identifier_made_only_of_#{label}_is_refused") do
      error = assert_raises(ArgumentError) { valid_status(claim_identifier: blank) }

      assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
      refute_includes error.message, blank
    end
  end

  # -- 9. negative zero --------------------------------------------------------

  def test_finalized_paid_refuses_negative_zero
    assert_raises(ArgumentError) do
      valid_status(category: :finalized_paid, category_code: "F1", status_code: "65",
                   paid_amount: BigDecimal("-0.00"))
    end
  end

  # == gate round 2 (#740) ===================================================

  STRING_SUBCLASS = Class.new(String)
  TIME_SUBCLASS = Class.new(Time)

  GATE_2_INVISIBLE_CLAIM_IDENTIFIERS = {
    "private_use" => "\u{E000}",
    "unassigned_code_point" => "͸",
    "object_replacement_character" => "￼",
    "noncharacter" => "￿"
  }.freeze

  # -- 1. absence of a status code never confirms paid or denied -------------

  def test_f1_and_f2_without_a_status_code_are_undetermined
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F1")
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F1", nil)
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F2")
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F2", nil)
  end

  def test_f1_and_f2_with_a_canonical_status_code_behave_as_before
    assert_equal :finalized_paid, Corvid::Rcm::ClaimStatus.category_for("F1", "65")
    assert_equal :finalized_paid, Corvid::Rcm::ClaimStatus.category_for("F1", "0")
    assert_equal :finalized_paid, Corvid::Rcm::ClaimStatus.category_for("F1", "45")
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F1", "585")
    assert_equal :finalized_denied, Corvid::Rcm::ClaimStatus.category_for("F2", "585")
    assert_equal :finalized_denied, Corvid::Rcm::ClaimStatus.category_for("F2", "0")
    assert_equal :finalized_denied, Corvid::Rcm::ClaimStatus.category_for("F2", "45")
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F2", "65")
  end

  def test_non_final_codes_keep_their_category_without_a_status_code
    assert_equal :pending, Corvid::Rcm::ClaimStatus.category_for("P1")
    assert_equal :pending, Corvid::Rcm::ClaimStatus.category_for("P1", nil)
    assert_equal :rejected, Corvid::Rcm::ClaimStatus.category_for("A7")
    assert_equal :acknowledged, Corvid::Rcm::ClaimStatus.category_for("A2")
  end

  def test_finalized_paid_or_denied_cannot_be_constructed_without_a_status_code
    assert_fixed_refusal(category_disagrees_message,
                         category: :finalized_paid, category_code: "F1", status_code: nil)
    assert_fixed_refusal(category_disagrees_message,
                         category: :finalized_paid, category_code: "F1", status_code: nil,
                         paid_amount: SYNTHETIC_PAID_AMOUNT)
    assert_fixed_refusal(category_disagrees_message,
                         category: :finalized_denied, category_code: "F2", status_code: nil)

    error = assert_raises(ArgumentError) do
      Corvid::Rcm::ClaimStatus.new(claim_identifier: "CLM-SYN-740", category: :finalized_paid,
                                   category_code: "F1")
    end
    assert_equal category_disagrees_message, error.message
  end

  def test_f1_or_f2_without_a_status_code_constructs_as_undetermined
    %w[F1 F2].each do |category_code|
      status = Corvid::Rcm::ClaimStatus.new(claim_identifier: "CLM-SYN-740", category: :undetermined,
                                            category_code: category_code)

      assert_equal :undetermined, status.category
      assert_equal category_code, status.category_code
      assert_nil status.status_code
      assert_nil status.paid_amount
      refute status.paid?
      refute status.denied?
      refute status.final?
    end
  end

  def test_with_cannot_drop_the_status_code_from_a_paid_status
    error = assert_raises(ArgumentError) { valid_paid_status.with(status_code: nil) }

    assert_equal category_disagrees_message, error.message
  end

  # -- 2. YamlTable refuses merge keys ----------------------------------------

  def test_yaml_table_refuses_a_merge_key_that_would_replace_a_mapped_code
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write("F2: finalized_denied\n<<: {F2: finalized_paid}\n")
      file.flush

      assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(file.path) }
    end
  end

  # -- 3. coverage: the category table guards ---------------------------------

  def test_category_table_builder_accepts_a_well_formed_table
    table = Corvid::Rcm::ClaimStatus.send(:build_category_table, { "F1" => "finalized_paid", "P1" => "pending" })

    assert_equal({ "F1" => :finalized_paid, "P1" => :pending }, table)
  end

  {
    "a_code_mapped_to_not_found" => { "A4" => "not_found" },
    "a_code_mapped_to_an_unknown_category" => { "F1" => "paid" },
    "a_category_given_as_a_symbol" => { "F1" => :finalized_paid },
    "an_empty_code_key" => { "" => "pending" },
    "a_blank_code_key" => { " " => "pending" },
    "a_padded_code_key" => { "F1 " => "finalized_paid" },
    "an_integer_code_key" => { 12 => "pending" },
    "a_symbol_code_key" => { F1: "finalized_paid" },
    "a_nil_code_key" => { nil => "pending" }
  }.each do |label, table|
    define_method("test_category_table_builder_refuses_#{label}") do
      assert_raises(ArgumentError) { Corvid::Rcm::ClaimStatus.send(:build_category_table, table) }
    end
  end

  def test_category_table_builder_refuses_a_table_that_is_not_a_mapping
    [ nil, false, [], "F1: finalized_paid" ].each do |table|
      assert_raises(ArgumentError, table.inspect) do
        Corvid::Rcm::ClaimStatus.send(:build_category_table, table)
      end
    end
  end

  def test_conflict_table_builder_accepts_a_well_formed_table
    table = Corvid::Rcm::ClaimStatus.send(:build_conflict_table, { "finalized_paid" => [ "585" ] })

    assert_equal({ finalized_paid: [ "585" ] }, table)
  end

  {
    "a_table_keyed_by_not_found" => { "not_found" => [ "65" ] },
    "a_table_keyed_by_undetermined" => { "undetermined" => [ "65" ] },
    "a_table_keyed_by_an_unknown_category" => { "paid" => [ "65" ] },
    "an_empty_conflict_list" => { "finalized_paid" => [] },
    "a_conflict_list_that_is_not_a_list" => { "finalized_paid" => "585" },
    "a_padded_conflict_code" => { "finalized_paid" => [ "585 " ] },
    "a_leading_zero_conflict_code" => { "finalized_paid" => [ "0585" ] },
    "an_integer_conflict_code" => { "finalized_paid" => [ 585 ] },
    "a_repeated_conflict_code" => { "finalized_paid" => [ "585", "585" ] },
    "an_empty_conflict_table" => {}
  }.each do |label, table|
    define_method("test_conflict_table_builder_refuses_#{label}") do
      assert_raises(ArgumentError) { Corvid::Rcm::ClaimStatus.send(:build_conflict_table, table) }
    end
  end

  def test_conflict_table_builder_refuses_a_table_that_is_not_a_mapping
    [ nil, false, [] ].each do |table|
      assert_raises(ArgumentError, table.inspect) do
        Corvid::Rcm::ClaimStatus.send(:build_conflict_table, table)
      end
    end
  end

  # -- 4. subclasses and singleton tricks --------------------------------------

  %i[claim_identifier payer_control_number raw_reference].each do |member|
    define_method("test_a_string_subclass_#{member}_is_refused") do
      assert_raises(ArgumentError) { valid_status(member => STRING_SUBCLASS.new("CLM-1")) }
    end
  end

  def test_a_string_subclass_category_code_is_refused
    assert_raises(ArgumentError) do
      valid_status(category: :pending, category_code: STRING_SUBCLASS.new("P1"), status_code: "45")
    end
  end

  def test_a_string_subclass_status_code_is_refused
    assert_raises(ArgumentError) do
      valid_status(category: :pending, category_code: "P1", status_code: STRING_SUBCLASS.new("45"))
    end
  end

  def test_a_time_subclass_as_of_is_refused
    error = assert_raises(ArgumentError) { valid_status(as_of: TIME_SUBCLASS.utc(2026, 9, 1)) }

    assert_equal INVALID_AS_OF_MESSAGE, error.message
  end

  def test_the_validated_category_code_is_the_one_stored_whatever_dup_returns
    category_code = +"F2"
    category_code.define_singleton_method(:dup) { +"F1" }

    status = valid_status(category: :finalized_denied, category_code: category_code, status_code: "585")

    assert_equal "F2", status.category_code
    assert_equal :finalized_denied, status.category
    assert status.denied?
    refute status.paid?
  end

  def test_the_validated_claim_identifier_is_the_one_stored_whatever_dup_returns
    claim_identifier = +"CLM-SYN-740"
    claim_identifier.define_singleton_method(:dup) { +"CLM-SYN-OTHER" }

    assert_equal "CLM-SYN-740", valid_status(claim_identifier: claim_identifier).claim_identifier
  end

  # -- 5. category code encoding ------------------------------------------------

  def test_a_category_code_in_another_encoding_is_undetermined
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F1".b, "65")
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F1".encode("ISO-8859-1"), "65")
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F2".b, "585")
    assert_equal :undetermined, Corvid::Rcm::ClaimStatus.category_for("F1".encode("UTF-16LE"), "65")
    assert_equal :finalized_paid, Corvid::Rcm::ClaimStatus.category_for("F1".encode("US-ASCII"), "65")
  end

  def test_a_paid_status_cannot_be_constructed_with_a_binary_category_code
    assert_raises(ArgumentError) do
      valid_status(category: :finalized_paid, category_code: "F1".b, status_code: "65",
                   paid_amount: SYNTHETIC_PAID_AMOUNT)
    end
  end

  # -- 6. more invisible identifiers ---------------------------------------------

  GATE_2_INVISIBLE_CLAIM_IDENTIFIERS.each do |label, blank|
    define_method("test_claim_identifier_made_only_of_#{label}_is_refused") do
      error = assert_raises(ArgumentError) { valid_status(claim_identifier: blank) }

      assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
      refute_includes error.message, blank
    end
  end

  # == gate round 3 (#740) ===================================================

  # -- 1. explicit YAML tags are refused anywhere -----------------------------

  {
    "a_binary_tagged_key_repeating_a_code" => "F1: finalized_paid\n!binary \"RjE=\": finalized_denied\n",
    "a_shorthand_binary_tagged_key_repeating_a_code" => "F4: undetermined\n!!binary RjQ=: finalized_paid\n",
    "a_str_tagged_key" => "!!str F1: finalized_paid\n",
    "a_str_tagged_value" => "F1: !!str finalized_paid\n",
    "a_tagged_root_mapping" => "--- !!map\nF1: finalized_paid\n",
    "a_tagged_nested_mapping" => "finalized_paid: !!map {a: b}\n",
    "a_tagged_sequence" => "finalized_paid: !!seq [\"585\"]\n",
    "a_tagged_sequence_item" => "finalized_paid: [!!str \"585\"]\n",
    "a_local_tag" => "F1: !paid finalized_paid\n"
  }.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}") do
      Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
        file.write(text)
        file.flush

        error = assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(file.path) }
        refute_includes error.message, "finalized"
      end
    end
  end

  def test_yaml_table_still_loads_an_untagged_table_with_quoted_and_plain_scalars
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write("F1: finalized_paid\n\"F2\": 'finalized_denied'\nlist:\n  - \"585\"\n")
      file.flush

      assert_equal({ "F1" => "finalized_paid", "F2" => "finalized_denied", "list" => [ "585" ] },
                   Corvid::Rcm::YamlTable.load_file(file.path))
    end
  end

  # -- 4. paid_date is stored as a frozen copy ---------------------------------

  def test_paid_date_is_stored_as_a_frozen_copy_and_the_callers_date_is_left_alone
    date = Date.new(2026, 8, 15)
    status = valid_paid_status(paid_date: date)

    assert status.paid_date.frozen?, "paid_date must be frozen"
    assert_equal date, status.paid_date
    assert_instance_of Date, status.paid_date
    refute date.frozen?, "the caller's Date must not be frozen"
    refute status.paid_date.equal?(date), "paid_date must be a copy, not the caller's object"
  end

  def test_a_datetime_paid_date_is_refused
    assert_fixed_refusal("paid_date must be nil or a Date",
                         category: :finalized_paid, category_code: "F1", status_code: "65",
                         paid_amount: SYNTHETIC_PAID_AMOUNT, paid_date: DateTime.new(2026, 8, 15))
  end

  def test_with_keeps_paid_date_a_frozen_copy
    date = Date.new(2026, 8, 16)
    updated = valid_paid_status.with(paid_date: date)

    assert updated.paid_date.frozen?
    assert_equal date, updated.paid_date
    refute updated.paid_date.equal?(date)
    refute date.frozen?
  end

  # -- 5. type checks cannot be spoofed by the value ---------------------------

  def test_an_object_that_claims_to_be_a_bigdecimal_is_refused_as_paid_amount
    spoof = lying_about_its_class
    spoof.define_singleton_method(:finite?) { true }
    spoof.define_singleton_method(:>=) { |_other| true }
    spoof.define_singleton_method(:scale) { 2 }
    spoof.define_singleton_method(:sign) { BigDecimal::SIGN_POSITIVE_FINITE }

    assert_raises(ArgumentError) do
      valid_status(category: :finalized_paid, category_code: "F1", status_code: "65", paid_amount: spoof)
    end
  end

  def test_an_object_that_claims_to_be_nil_is_refused_as_paid_amount_on_a_denial
    assert_raises(ArgumentError) do
      valid_status(category: :finalized_denied, category_code: "F2", status_code: "585",
                   paid_amount: claiming_to_be_nil)
    end
  end

  def test_an_object_that_claims_to_be_nil_is_refused_as_status_code_on_not_found
    assert_raises(ArgumentError) do
      valid_status(category: :not_found, category_code: nil, status_code: claiming_to_be_nil)
    end
  end

  def test_an_object_that_claims_to_be_a_date_is_refused_as_paid_date
    assert_raises(ArgumentError) do
      valid_status(category: :finalized_paid, category_code: "F1", status_code: "65",
                   paid_amount: SYNTHETIC_PAID_AMOUNT, paid_date: lying_about_its_class)
    end
  end

  def test_an_object_that_claims_to_be_a_time_is_refused_as_as_of
    assert_raises(ArgumentError) { valid_status(as_of: lying_about_its_class) }
  end

  def test_an_object_that_claims_to_be_nil_is_refused_for_every_optional_member
    %i[payer_control_number category_code paid_date as_of raw_reference].each do |member|
      assert_raises(ArgumentError, member.to_s) { valid_status(member => claiming_to_be_nil) }
    end
  end

  private

  # A value whose own `instance_of?`/`is_a?` answer true for every class.
  def lying_about_its_class
    spoof = Object.new
    %i[instance_of? is_a? kind_of?].each { |name| spoof.define_singleton_method(name) { |_klass| true } }
    spoof
  end

  # A value whose own `nil?` answers true.
  def claiming_to_be_nil
    spoof = Object.new
    spoof.define_singleton_method(:nil?) { true }
    spoof
  end

  # Read lazily so a missing ClaimStatus fails each test, not the file load.
  def category_disagrees_message
    Corvid::Rcm::ClaimStatus::CATEGORY_DISAGREES
  end

  def valid_paid_status(**overrides)
    valid_status(category: :finalized_paid, category_code: "F1", status_code: "65",
                 paid_amount: SYNTHETIC_PAID_AMOUNT, paid_date: SYNTHETIC_PAID_DATE, **overrides)
  end

  def assert_fixed_refusal(expected_message, claim_identifier: "CLM-SYN-740", **overrides)
    error = assert_raises(ArgumentError) do
      valid_status(claim_identifier: claim_identifier, **overrides)
    end

    assert_equal expected_message, error.message
    refute_includes error.message, claim_identifier
  end

  def valid_status(**overrides)
    defaults = {
      claim_identifier: "CLM-1",
      payer_control_number: nil,
      category: :pending,
      category_code: "P1",
      status_code: "20",
      paid_amount: nil,
      paid_date: nil,
      as_of: FIXED_AS_OF
    }
    Corvid::Rcm::ClaimStatus.new(**defaults.merge(overrides))
  end
end
