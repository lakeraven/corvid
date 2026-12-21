# frozen_string_literal: true

require "minitest/autorun"
require "corvid/resource_type_registry"

# corvid#334 (first slice): process-wide registry of resource types that a
# Corvid::Resource row may carry. Shaped like Corvid::ProgramRegistry.
class Corvid::ResourceTypeRegistryTest < Minitest::Test
  DEFAULT_CODES = %w[housing_unit treatment_bed in_home_support_slot].freeze

  def setup
    Corvid::ResourceTypeRegistry.reset!
  end

  def teardown
    Corvid::ResourceTypeRegistry.reset!
  end

  # -- defaults -----------------------------------------------------------------

  def test_reset_restores_exactly_the_built_in_defaults
    assert_equal DEFAULT_CODES.sort, Corvid::ResourceTypeRegistry.codes.sort
  end

  def test_built_in_defaults_are_registered
    DEFAULT_CODES.each do |code|
      assert Corvid::ResourceTypeRegistry.registered?(code), "expected built-in resource type #{code}"
    end
  end

  def test_codes_are_strings
    assert Corvid::ResourceTypeRegistry.codes.all? { |c| c.is_a?(String) }
  end

  def test_reset_drops_host_registrations
    Corvid::ResourceTypeRegistry.register("respite_slot_334", display_name: "Respite slot")
    assert Corvid::ResourceTypeRegistry.registered?("respite_slot_334")

    Corvid::ResourceTypeRegistry.reset!

    refute Corvid::ResourceTypeRegistry.registered?("respite_slot_334")
    assert_equal DEFAULT_CODES.sort, Corvid::ResourceTypeRegistry.codes.sort
  end

  # -- register -----------------------------------------------------------------

  def test_register_returns_entry_with_code_and_display_name
    entry = Corvid::ResourceTypeRegistry.register("respite_slot_334", display_name: "Respite slot")
    assert_equal "respite_slot_334", entry.code
    assert_equal "Respite slot", entry.display_name
    assert_kind_of Struct, entry
  end

  def test_register_converts_code_with_to_s
    entry = Corvid::ResourceTypeRegistry.register(:respite_slot_334, display_name: "Respite slot")
    assert_equal "respite_slot_334", entry.code
    assert Corvid::ResourceTypeRegistry.registered?("respite_slot_334")
    assert_includes Corvid::ResourceTypeRegistry.codes, "respite_slot_334"
  end

  def test_register_adds_to_codes_without_dropping_defaults
    Corvid::ResourceTypeRegistry.register("respite_slot_334", display_name: "Respite slot")
    assert_equal (DEFAULT_CODES + [ "respite_slot_334" ]).sort, Corvid::ResourceTypeRegistry.codes.sort
  end

  def test_register_refuses_malformed_codes
    [ "", "Housing", "1unit", "_unit", "unit-334", "unit 334", "unit.334", "unit334\n", nil ].each do |bad|
      assert_raises(ArgumentError, "expected #{bad.inspect} to be refused") do
        Corvid::ResourceTypeRegistry.register(bad, display_name: "Bad")
      end
    end
    assert_equal DEFAULT_CODES.sort, Corvid::ResourceTypeRegistry.codes.sort
  end

  def test_register_refuses_blank_display_name
    [ nil, "", "   " ].each do |blank|
      assert_raises(ArgumentError, "expected display_name #{blank.inspect} to be refused") do
        Corvid::ResourceTypeRegistry.register("respite_slot_334", display_name: blank)
      end
    end
    refute Corvid::ResourceTypeRegistry.registered?("respite_slot_334")
  end

  def test_re_registering_a_code_replaces_its_entry
    Corvid::ResourceTypeRegistry.register("respite_slot_334", display_name: "First name")
    Corvid::ResourceTypeRegistry.register("respite_slot_334", display_name: "Second name")

    assert_equal "Second name", Corvid::ResourceTypeRegistry.find("respite_slot_334").display_name
    assert_equal 1, Corvid::ResourceTypeRegistry.codes.count("respite_slot_334")
  end

  def test_re_registering_a_default_replaces_it
    Corvid::ResourceTypeRegistry.register("treatment_bed", display_name: "Renamed bed 334")
    assert_equal "Renamed bed 334", Corvid::ResourceTypeRegistry.find("treatment_bed").display_name
    assert_equal DEFAULT_CODES.sort, Corvid::ResourceTypeRegistry.codes.sort
  end

  # -- find ---------------------------------------------------------------------

  def test_find_returns_entry_for_known_code
    entry = Corvid::ResourceTypeRegistry.find("housing_unit")
    refute_nil entry
    assert_equal "housing_unit", entry.code
    assert_kind_of String, entry.display_name
    refute_empty entry.display_name.strip
  end

  def test_find_returns_nil_for_nil_blank_or_unknown
    assert_nil Corvid::ResourceTypeRegistry.find(nil)
    assert_nil Corvid::ResourceTypeRegistry.find("")
    assert_nil Corvid::ResourceTypeRegistry.find("not_a_resource_type_334")
  end

  # -- registered? --------------------------------------------------------------

  def test_registered_is_false_for_nil_blank_or_unknown_and_never_raises
    assert_equal false, Corvid::ResourceTypeRegistry.registered?(nil)
    assert_equal false, Corvid::ResourceTypeRegistry.registered?("")
    assert_equal false, Corvid::ResourceTypeRegistry.registered?("not_a_resource_type_334")
  end

  def test_registered_is_true_for_known_code
    assert_equal true, Corvid::ResourceTypeRegistry.registered?("in_home_support_slot")
  end
end
