# frozen_string_literal: true

require "minitest/autorun"
require "tempfile"
require "corvid/rcm"

# The strict YAML data-table loader (#1169, part of #740). Every refusal is an
# ArgumentError with a fixed message that names no key, so a table cannot load
# differently from the rows written in it.
class Corvid::Rcm::YamlTableTest < Minitest::Test
  def test_a_yaml_table_with_a_repeated_key_is_refused_without_naming_it
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write("SYN-KEY-1: a\nnested:\n  x: 1\n  x: 2\n")
      file.flush

      error = assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(file.path) }
      assert_equal Corvid::Rcm::YamlTable::DUPLICATE_KEY, error.message
    end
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

  def test_yaml_table_refuses_a_merge_key_that_would_replace_a_mapped_code
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write("F2: finalized_denied\n<<: {F2: finalized_paid}\n")
      file.flush

      assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(file.path) }
    end
  end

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

  def test_yaml_table_refuses_an_empty_file_as_not_one_document
    assert_refused "", Corvid::Rcm::YamlTable::NOT_ONE_DOCUMENT
  end

  def test_yaml_table_refuses_a_comment_only_file_as_not_one_document
    assert_refused "# only a comment\n", Corvid::Rcm::YamlTable::NOT_ONE_DOCUMENT
  end

  def test_yaml_table_refuses_two_documents_as_not_one_document
    assert_refused "a: 1\n---\nb: 2\n", Corvid::Rcm::YamlTable::NOT_ONE_DOCUMENT
  end

  def test_yaml_table_refuses_a_sequence_root_as_not_a_mapping
    assert_refused "- a\n- b\n", Corvid::Rcm::YamlTable::NOT_A_MAPPING
  end

  def test_yaml_table_refuses_a_plain_scalar_root_as_not_a_mapping
    assert_refused "just a scalar\n", Corvid::Rcm::YamlTable::NOT_A_MAPPING
  end

  def test_yaml_table_refuses_a_flow_sequence_key_as_non_scalar_key
    assert_refused "? [a, b]\n: c\n", Corvid::Rcm::YamlTable::NON_SCALAR_KEY
  end

  def test_yaml_table_refuses_a_quoted_merge_key_with_the_merge_key_message
    assert_refused "\"<<\": {F2: finalized_paid}\n", Corvid::Rcm::YamlTable::MERGE_KEY
  end

  def test_yaml_table_refuses_a_bare_merge_key_with_the_merge_key_message
    assert_refused "F2: finalized_denied\n<<: {F2: finalized_paid}\n", Corvid::Rcm::YamlTable::MERGE_KEY
  end

  def test_yaml_table_refuses_an_anchor_without_an_alias
    assert_refused "a: &x {b: 1}\nc: 2\n", Corvid::Rcm::YamlTable::ALIAS_OR_ANCHOR
  end

  def test_yaml_table_refuses_an_alias
    assert_refused "a: &x {b: 1}\nc: *x\n", Corvid::Rcm::YamlTable::ALIAS_OR_ANCHOR
  end

  def test_yaml_table_refuses_a_top_level_key_repeated_once_quoted_and_once_plain
    assert_refused "F1: a\n\"F1\": b\n", Corvid::Rcm::YamlTable::DUPLICATE_KEY
  end

  def test_yaml_table_refuses_a_tagged_value_with_the_explicit_tag_message
    assert_refused "K: !!str v\n", Corvid::Rcm::YamlTable::EXPLICIT_TAG
  end

  def test_yaml_table_loads_a_well_formed_nested_table_deep_frozen
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write("F1: finalized_paid\nnested:\n  inner: value\nlist:\n  - \"585\"\n")
      file.flush

      table = Corvid::Rcm::YamlTable.load_file(file.path)

      assert table.frozen?
      assert table["nested"].frozen?
      assert table["list"].frozen?
      assert table["F1"].frozen?
      assert table["list"].first.frozen?
    end
  end

  def test_yaml_table_refusal_messages_name_no_key_from_the_input
    [
      "F1: a\nnested:\n  F1: 1\n  F1: 2\n",
      "F1: a\n\"F1\": b\n",
      "F1: x\n\"<<\": {F1: y}\n",
      "F1: x\n<<: {F1: y}\n",
      "F1: &F1 {b: 1}\nc: *F1\n",
      "F1: !!str v\n",
      "? [F1, b]\n: c\n",
      "a: 1\n---\nF1: 2\n",
      "- F1\n",
      "F1\n"
    ].each do |text|
      Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
        file.write(text)
        file.flush

        error = assert_raises(ArgumentError, text) { Corvid::Rcm::YamlTable.load_file(file.path) }
        refute_includes error.message, "F1"
      end
    end
  end

  private

  def assert_refused(text, expected_message)
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write(text)
      file.flush

      error = assert_raises(ArgumentError, text) { Corvid::Rcm::YamlTable.load_file(file.path) }
      assert_equal expected_message, error.message
    end
  end
end
