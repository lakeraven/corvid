# frozen_string_literal: true

require "minitest/autorun"
require "corvid/program_registry"

class Corvid::ProgramRegistryTest < Minitest::Test
  def setup
    Corvid::ProgramRegistry.reset!
  end

  def teardown
    Corvid::ProgramRegistry.reset!
  end

  # -- Built-in IHS programs are registered ------------------------------------

  def test_built_in_ihs_programs_are_present_after_reset
    %w[immunization sti tb neonatal lead hep_b communicable_disease].each do |code|
      assert Corvid::ProgramRegistry.exists?(code), "expected built-in program #{code}"
    end
  end

  def test_codes_returns_all_registered_codes
    codes = Corvid::ProgramRegistry.codes
    assert_includes codes, "tb"
    assert_includes codes, "hep_b"
  end

  # -- find --------------------------------------------------------------------

  def test_find_returns_entry_for_known_code
    entry = Corvid::ProgramRegistry.find("tb")
    refute_nil entry
    assert_equal "tb", entry.code
    assert_kind_of String, entry.display_name
    assert_kind_of Array, entry.milestones
  end

  def test_find_returns_nil_for_unknown_code
    assert_nil Corvid::ProgramRegistry.find("not_a_real_program")
  end

  def test_find_accepts_symbol_or_string
    assert_equal Corvid::ProgramRegistry.find("tb"), Corvid::ProgramRegistry.find(:tb)
  end

  # -- Built-in milestone ladders ---------------------------------------------

  def test_tb_program_carries_milestone_ladder
    keys = Corvid::ProgramRegistry.find("tb").milestones.map { |m| m[:key] }
    assert_equal %w[initial_skin_test chest_xray treatment_start followup_6mo], keys
  end

  def test_hep_b_program_carries_post_vaccination_test_at_270_days
    post = Corvid::ProgramRegistry.find("hep_b").milestones.find { |m| m[:key] == "post_vaccination_test" }
    refute_nil post
    assert_equal 270, post[:days_after_anchor]
  end

  def test_legacy_enum_only_programs_have_empty_milestones
    # Programs that existed in the old PROGRAM_TYPES enum but had no
    # MILESTONE_TEMPLATES entry (sti, neonatal, lead, communicable_disease)
    # remain registered with an empty milestone ladder so existing data passes
    # validation while clinical templates can be added later.
    %w[sti neonatal lead communicable_disease].each do |code|
      entry = Corvid::ProgramRegistry.find(code)
      refute_nil entry, "expected legacy enum program #{code} to be registered"
      assert_equal [], entry.milestones, "expected #{code} to have no milestones yet"
    end
  end

  # -- Host extension ----------------------------------------------------------

  def test_host_can_register_a_new_program
    Corvid::ProgramRegistry.register(
      "access_bh",
      display_name: "ACCESS Behavioral Health",
      milestones: [
        { key: "initial_phq9", description: "Initial PHQ-9", days_after_anchor: 0, required: true }
      ]
    )

    assert Corvid::ProgramRegistry.exists?("access_bh")
    entry = Corvid::ProgramRegistry.find("access_bh")
    assert_equal "ACCESS Behavioral Health", entry.display_name
    assert_equal "initial_phq9", entry.milestones.first[:key]
  end

  def test_register_does_not_lose_defaults
    Corvid::ProgramRegistry.register("custom_program", display_name: "Custom", milestones: [])
    assert Corvid::ProgramRegistry.exists?("tb"), "registering a custom program must not blow away IHS defaults"
    assert Corvid::ProgramRegistry.exists?("custom_program")
  end

  def test_register_overrides_existing_code
    Corvid::ProgramRegistry.register("tb", display_name: "Custom TB", milestones: [])
    assert_equal "Custom TB", Corvid::ProgramRegistry.find("tb").display_name
    assert_equal [], Corvid::ProgramRegistry.find("tb").milestones
  end

  def test_register_freezes_milestone_array
    Corvid::ProgramRegistry.register(
      "frozen_test",
      display_name: "Frozen Test",
      milestones: [ { key: "x", description: "x", days_after_anchor: 0, required: true } ]
    )
    entry = Corvid::ProgramRegistry.find("frozen_test")
    assert entry.milestones.frozen?, "expected milestones array to be frozen"
  end

  # -- exists? -----------------------------------------------------------------

  def test_exists_returns_true_for_registered
    assert Corvid::ProgramRegistry.exists?("tb")
  end

  def test_exists_returns_false_for_unregistered
    refute Corvid::ProgramRegistry.exists?("not_real")
  end

  def test_exists_accepts_symbol
    assert Corvid::ProgramRegistry.exists?(:tb)
  end

  # -- Milestone normalization & validation -----------------------------------

  def test_register_accepts_string_keyed_milestones
    Corvid::ProgramRegistry.register(
      "string_keyed",
      display_name: "String Keyed",
      milestones: [
        { "key" => "step_one", "description" => "First", "days_after_anchor" => 0, "required" => true }
      ]
    )
    milestone = Corvid::ProgramRegistry.find("string_keyed").milestones.first
    assert_equal "step_one", milestone[:key]
    assert_equal "First", milestone[:description]
    assert_equal 0, milestone[:days_after_anchor]
    assert_equal true, milestone[:required]
  end

  def test_register_defaults_required_to_false_when_omitted
    Corvid::ProgramRegistry.register(
      "default_required",
      display_name: "Default Required",
      milestones: [ { key: "x", description: "x", days_after_anchor: 0 } ]
    )
    assert_equal false, Corvid::ProgramRegistry.find("default_required").milestones.first[:required]
  end

  def test_register_raises_when_milestone_is_missing_key
    assert_raises(ArgumentError) do
      Corvid::ProgramRegistry.register(
        "missing_key",
        display_name: "Missing Key",
        milestones: [ { description: "no key", days_after_anchor: 0 } ]
      )
    end
  end

  def test_register_raises_when_milestone_is_missing_description
    assert_raises(ArgumentError) do
      Corvid::ProgramRegistry.register(
        "missing_desc",
        display_name: "Missing Desc",
        milestones: [ { key: "x", days_after_anchor: 0 } ]
      )
    end
  end

  def test_register_raises_when_milestone_is_missing_days_after_anchor
    assert_raises(ArgumentError) do
      Corvid::ProgramRegistry.register(
        "missing_days",
        display_name: "Missing Days",
        milestones: [ { key: "x", description: "x" } ]
      )
    end
  end

  def test_register_raises_when_days_after_anchor_is_not_integer
    assert_raises(ArgumentError) do
      Corvid::ProgramRegistry.register(
        "bad_days",
        display_name: "Bad Days",
        milestones: [ { key: "x", description: "x", days_after_anchor: "soon" } ]
      )
    end
  end

  def test_register_raises_when_required_is_not_boolean
    assert_raises(ArgumentError) do
      Corvid::ProgramRegistry.register(
        "bad_required",
        display_name: "Bad Required",
        milestones: [ { key: "x", description: "x", days_after_anchor: 0, required: "true" } ]
      )
    end
  end

  def test_register_raises_when_milestone_is_not_a_hash
    assert_raises(ArgumentError) do
      Corvid::ProgramRegistry.register(
        "bad_shape",
        display_name: "Bad Shape",
        milestones: [ "not a hash" ]
      )
    end
  end

  def test_normalized_milestone_hashes_are_frozen
    Corvid::ProgramRegistry.register(
      "frozen_hashes",
      display_name: "Frozen Hashes",
      milestones: [ { key: "x", description: "x", days_after_anchor: 0, required: true } ]
    )
    milestone = Corvid::ProgramRegistry.find("frozen_hashes").milestones.first
    assert milestone.frozen?, "expected milestone hash to be frozen"
  end

  # -- CHR program templates (#105) --------------------------------------------

  CHR_CODES = %w[chr_diabetes_prevention chr_elder_care chr_maternal_health].freeze

  def test_chr_template_codes_constant_lists_exactly_the_three_chr_codes
    codes = Corvid::ProgramRegistry::CHR_TEMPLATE_CODES
    assert codes.frozen?, "expected CHR_TEMPLATE_CODES to be frozen"
    assert_equal CHR_CODES.sort, codes.map(&:to_s).sort
  end

  def test_chr_templates_are_built_in_after_reset
    CHR_CODES.each do |code|
      assert Corvid::ProgramRegistry.exists?(code), "expected built-in CHR template #{code}"
      entry = Corvid::ProgramRegistry.find(code)
      refute_empty entry.display_name.to_s.strip, "#{code} needs a display name"
      refute_empty entry.milestones, "#{code} needs a non-empty milestone ladder"
    end
  end

  def test_chr_template_ladders_are_well_formed_and_sorted
    CHR_CODES.each do |code|
      entry = Corvid::ProgramRegistry.find(code)
      refute_nil entry, "expected built-in CHR template #{code}"
      ladder = entry.milestones
      refute_empty ladder, code
      ladder.each do |m|
        refute_empty m[:key].to_s.strip, "#{code}: blank key #{m.inspect}"
        refute_empty m[:description].to_s.strip, "#{code}: blank description #{m.inspect}"
        assert_kind_of Integer, m[:days_after_anchor]
        assert_operator m[:days_after_anchor], :>=, 0
        assert_includes [ true, false ], m[:required]
      end
      keys = ladder.map { |m| m[:key] }
      assert_equal keys.uniq, keys, "#{code}: duplicate milestone keys"
      assert ladder.any? { |m| m[:required] }, "#{code}: needs a required milestone"
      days = ladder.map { |m| m[:days_after_anchor] }
      assert_equal days.sort, days, "#{code}: ladder must be sorted by days_after_anchor"
      assert_equal 0, ladder.first[:days_after_anchor], "#{code}: first milestone must be day 0"
    end
  end

  def test_chr_templates_are_dropped_by_clear
    Corvid::ProgramRegistry.clear!
    CHR_CODES.each { |code| refute Corvid::ProgramRegistry.exists?(code) }
  end

  # -- reset! / clear! ---------------------------------------------------------

  def test_reset_clears_host_registrations_but_restores_defaults
    Corvid::ProgramRegistry.register("custom", display_name: "Custom", milestones: [])
    assert Corvid::ProgramRegistry.exists?("custom")

    Corvid::ProgramRegistry.reset!

    refute Corvid::ProgramRegistry.exists?("custom"), "reset! should drop host registrations"
    assert Corvid::ProgramRegistry.exists?("tb"), "reset! should restore defaults"
  end

  def test_clear_drops_everything_including_defaults
    Corvid::ProgramRegistry.clear!
    refute Corvid::ProgramRegistry.exists?("tb")
    assert_equal [], Corvid::ProgramRegistry.codes
  end

  # -- Outcome vocabularies (corvid#332) ---------------------------------------
  #
  # Each program may declare the life-outcome codes a case outcome can carry.
  # There is no hardcoded vocabulary: built-ins carry none, and an unknown
  # program has no permitted outcomes rather than "anything goes".

  HOUSING_CODES = %w[housed returned_to_homelessness lost_to_contact].freeze

  def register_housing(outcome_codes = HOUSING_CODES)
    Corvid::ProgramRegistry.register(
      "housing_support_332", display_name: "Housing Support", outcome_codes: outcome_codes
    )
  end

  def assert_outcome_codes_refused(outcome_codes, code: "bad_vocab_332")
    error = assert_raises(ArgumentError, "expected #{outcome_codes.inspect} to be refused") do
      Corvid::ProgramRegistry.register(code, display_name: "Bad Vocab", outcome_codes: outcome_codes)
    end
    # The refusal must come from validating the vocabulary, not from the keyword being unknown.
    refute_match(/unknown keyword/, error.message)
  end

  def test_register_stores_outcome_codes_in_order
    register_housing
    assert_equal HOUSING_CODES, Corvid::ProgramRegistry.find("housing_support_332").outcome_codes
  end

  def test_register_without_outcome_codes_defaults_to_empty
    Corvid::ProgramRegistry.register("no_vocab_332", display_name: "No Vocab", milestones: [])
    assert_equal [], Corvid::ProgramRegistry.find("no_vocab_332").outcome_codes
    assert_equal [], Corvid::ProgramRegistry.outcome_codes("no_vocab_332")
  end

  def test_register_accepts_outcome_codes_alongside_milestones
    Corvid::ProgramRegistry.register(
      "both_332",
      display_name: "Both",
      milestones: [ { key: "intake", description: "Intake", days_after_anchor: 0, required: true } ],
      outcome_codes: %w[enrolled]
    )
    entry = Corvid::ProgramRegistry.find("both_332")
    assert_equal "intake", entry.milestones.first[:key]
    assert_equal %w[enrolled], entry.outcome_codes
  end

  def test_outcome_codes_array_and_entries_are_frozen
    register_housing
    codes = Corvid::ProgramRegistry.find("housing_support_332").outcome_codes
    assert_kind_of Array, codes
    assert codes.frozen?, "expected outcome_codes array to be frozen"
    codes.each { |c| assert c.frozen?, "expected #{c.inspect} to be frozen" }
    assert_raises(FrozenError) { codes << "employed" }
  end

  def test_symbol_outcome_codes_are_stored_as_strings_in_order
    register_housing(%i[lost_to_contact housed])
    codes = Corvid::ProgramRegistry.find("housing_support_332").outcome_codes
    assert_equal %w[lost_to_contact housed], codes
    codes.each { |c| assert_instance_of String, c }
  end

  def test_every_built_in_program_has_no_outcome_vocabulary
    Corvid::ProgramRegistry.codes.each do |code|
      assert_equal [], Corvid::ProgramRegistry.find(code).outcome_codes, "built-in #{code} must not hardcode outcomes"
      assert_equal [], Corvid::ProgramRegistry.outcome_codes(code)
    end
    assert_includes Corvid::ProgramRegistry.codes, "tb"
  end

  def test_outcome_codes_lookup_returns_the_program_list
    register_housing
    assert_equal HOUSING_CODES, Corvid::ProgramRegistry.outcome_codes("housing_support_332")
    assert_equal HOUSING_CODES, Corvid::ProgramRegistry.outcome_codes(:housing_support_332)
  end

  def test_outcome_codes_for_an_unregistered_program_is_empty
    assert_equal [], Corvid::ProgramRegistry.outcome_codes("not_a_real_program_332")
    assert_equal [], Corvid::ProgramRegistry.outcome_codes(nil)
  end

  def test_outcome_codes_after_clear_is_empty
    register_housing
    Corvid::ProgramRegistry.clear!
    assert_equal [], Corvid::ProgramRegistry.outcome_codes("housing_support_332")
  end

  def test_outcome_codes_lookup_cannot_be_used_to_widen_the_vocabulary
    register_housing
    returned = Corvid::ProgramRegistry.outcome_codes("housing_support_332")
    assert_raises(FrozenError) { returned << "employed" }
    assert_equal HOUSING_CODES, Corvid::ProgramRegistry.outcome_codes("housing_support_332")
  end

  def test_register_raises_when_outcome_codes_is_not_an_array
    [ nil, "housed", :housed, { housed: true }, Set.new([ "housed" ]) ].each do |bad|
      assert_outcome_codes_refused(bad)
    end
  end

  def test_register_raises_when_an_outcome_code_is_not_a_string_or_symbol
    [ [ 1 ], [ nil ], [ [ "housed" ] ], [ true ], [ "housed", 2 ] ].each do |bad|
      assert_outcome_codes_refused(bad)
    end
  end

  def test_register_raises_when_an_outcome_code_is_not_lower_snake
    [ "", "Housed", "housed ", " housed", "1x", "_housed", "housed-out", "housed\n", "a" * 65, :Housed ].each do |bad|
      assert_outcome_codes_refused([ bad ])
    end
  end

  def test_register_accepts_outcome_codes_at_the_format_boundaries
    boundary = [ "a", "a#{'b' * 63}", "x1_2" ]
    Corvid::ProgramRegistry.register("boundary_332", display_name: "Boundary", outcome_codes: boundary)
    assert_equal boundary, Corvid::ProgramRegistry.outcome_codes("boundary_332")
    assert_equal 64, boundary[1].length
  end

  def test_register_raises_on_duplicate_outcome_codes
    assert_outcome_codes_refused(%w[housed housed])
    assert_outcome_codes_refused([ :housed, "housed" ])
  end

  def test_a_refused_vocabulary_registers_nothing
    assert_outcome_codes_refused([ "Housed" ], code: "refused_new_332")
    refute Corvid::ProgramRegistry.exists?("refused_new_332")
    assert_equal [], Corvid::ProgramRegistry.outcome_codes("refused_new_332")

    register_housing
    assert_outcome_codes_refused(%w[housed housed], code: "housing_support_332")
    assert_equal HOUSING_CODES, Corvid::ProgramRegistry.outcome_codes("housing_support_332")
  end

  def test_reset_drops_host_registered_vocabularies
    register_housing
    Corvid::ProgramRegistry.register("tb", display_name: "Custom TB", outcome_codes: %w[completed_treatment])
    assert_equal %w[completed_treatment], Corvid::ProgramRegistry.outcome_codes("tb")

    Corvid::ProgramRegistry.reset!

    assert_equal [], Corvid::ProgramRegistry.outcome_codes("tb")
    assert_equal [], Corvid::ProgramRegistry.outcome_codes("housing_support_332")
    refute Corvid::ProgramRegistry.exists?("housing_support_332")
  end
end
