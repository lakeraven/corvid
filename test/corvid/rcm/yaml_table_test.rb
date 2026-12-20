# frozen_string_literal: true

require "minitest/autorun"
require "tempfile"
require "tmpdir"
require "timeout"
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
    {
      "\"<<\": {F2: finalized_paid}\n" => Corvid::Rcm::YamlTable::MERGE_KEY,
      "a: &x {b: 1}\nc: *x\n" => Corvid::Rcm::YamlTable::ALIAS_OR_ANCHOR,
      "---\n" => Corvid::Rcm::YamlTable::NOT_A_MAPPING
    }.each do |text, expected|
      assert_refused text, expected
    end
  end

  def test_yaml_table_refuses_a_merge_key_that_would_replace_a_mapped_code
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write("F2: finalized_denied\n<<: {F2: finalized_paid}\n")
      file.flush

      error = assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(file.path) }
      assert_equal Corvid::Rcm::YamlTable::MERGE_KEY, error.message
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
        assert_equal Corvid::Rcm::YamlTable::EXPLICIT_TAG, error.message
        assert_nil error.cause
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

  RETYPED_TEXTS = {
    "a_leading_zero_key" => "010: paid\n",
    "a_yes_value" => "F1: yes\n",
    "a_no_key" => "NO: x\n",
    "a_tilde_key" => "~: x\n",
    "a_sexagesimal_key" => "1:30: x\n",
    "a_dot_inf_value" => "F1: .inf\n",
    "a_hex_value" => "F1: 0x1F\n",
    "an_underscored_integer_value" => "F1: 1_000\n",
    "a_null_value" => "F1: null\n",
    "a_true_value" => "F1: true\n",
    "an_integer_value" => "F1: 585\n",
    "a_float_value" => "F1: 1.5\n",
    "a_date_value" => "F1: 2026-01-01\n",
    "a_symbol_value" => "F1: :sym\n",
    "a_nested_value" => "n:\n  k: yes\n",
    "a_sequence_item" => "l:\n  - 585\n",
    "two_keys_that_would_load_as_one_integer" => "010: a\n8: b\n"
  }.freeze

  RETYPED_TEXTS.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}_as_a_retyped_plain_scalar") do
      assert_refused text, Corvid::Rcm::YamlTable::PLAIN_SCALAR_RETYPED
    end
  end

  def test_yaml_table_loads_quoted_scalars_as_the_exact_string_written
    {
      "\"010\": \"yes\"\n" => { "010" => "yes" },
      "F1: \"null\"\n" => { "F1" => "null" },
      "F1: '2026-01-01'\n" => { "F1" => "2026-01-01" },
      "l:\n  - \"585\"\n" => { "l" => [ "585" ] }
    }.each do |text, expected|
      assert_equal expected, load_text(text), text
    end
  end

  def test_yaml_table_loads_a_block_scalar_as_a_string
    assert_equal({ "F1" => "yes\n" }, load_text("F1: |\n  yes\n"))
  end

  def test_yaml_table_loads_only_string_keys_at_every_depth
    table = load_text("F1: finalized_paid\nn:\n  inner: value\n  deeper:\n    k: v\nl:\n  - \"585\"\n")

    assert table.keys.all?(String)
    assert table["n"].keys.all?(String)
    assert table["n"]["deeper"].keys.all?(String)
  end

  def test_yaml_table_refuses_an_empty_root_mapping_as_an_empty_table
    assert_refused "{}\n", Corvid::Rcm::YamlTable::EMPTY_TABLE
  end

  {
    "a_null_value" => "F1:\n",
    "an_empty_single_quoted_value" => "F1: ''\n",
    "an_empty_double_quoted_value" => "F1: \"\"\n",
    "a_whitespace_only_quoted_value" => "F1: \"  \"\n",
    "an_empty_nested_mapping" => "F1: {}\n",
    "an_empty_sequence" => "F1: []\n",
    "an_empty_sequence_item" => "l:\n  -\n",
    "a_nested_empty_value" => "n:\n  k:\n"
  }.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}_as_an_empty_value") do
      assert_refused text, Corvid::Rcm::YamlTable::EMPTY_VALUE
    end
  end

  def test_yaml_table_refuses_malformed_yaml_with_the_malformed_message
    [ "F1: [\n", "F1: \"unterminated\n" ].each do |text|
      assert_refused text, Corvid::Rcm::YamlTable::MALFORMED
    end
  end

  def test_yaml_table_refuses_a_bare_document_marker_as_not_a_mapping
    assert_refused "---\n", Corvid::Rcm::YamlTable::NOT_A_MAPPING
  end

  def test_yaml_table_refuses_two_keys_that_load_as_one_with_the_retyped_message
    assert_refused "010: a\n8: b\n", Corvid::Rcm::YamlTable::PLAIN_SCALAR_RETYPED
  end

  def test_yaml_table_refuses_a_missing_path_as_unreadable_without_the_path_or_a_cause
    path = File.join(Dir.tmpdir, "corvid-syn-missing-#{Process.pid}-#{rand(1_000_000)}.yml")

    error = assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(path) }

    assert_equal Corvid::Rcm::YamlTable::UNREADABLE, error.message
    refute_includes error.message, path
    refute_includes error.message, File.basename(path)
    assert_nil error.cause
  end

  def test_yaml_table_refuses_a_directory_as_unreadable_without_the_path
    Dir.mktmpdir("corvid-syn-dir-") do |dir|
      error = assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(dir) }

      assert_equal Corvid::Rcm::YamlTable::UNREADABLE, error.message
      refute_includes error.message, dir
      assert_nil error.cause
    end
  end

  def test_yaml_table_refuses_invalid_utf8_bytes_without_naming_the_path_or_a_byte
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.binmode
      file.write("F1: \xFF\xFE\n".b)
      file.flush

      error = assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(file.path) }

      assert_equal Corvid::Rcm::YamlTable::UNREADABLE, error.message
      refute_includes error.message, file.path
      refute_includes error.message, "F1"
      assert_nil error.cause
    end
  end

  def test_yaml_table_refusals_carry_no_cause
    [ "F1: [\n", "F1: 2026-01-01\n", "F1: :sym\n", "F1: \"unterminated\n" ].each do |text|
      error = refusal_for(text)

      assert_nil error.cause, text
    end
  end

  def test_yaml_table_refusal_messages_for_retyped_and_empty_and_malformed_text_name_no_key_or_value
    texts = RETYPED_TEXTS.values + [
      "F1:\n", "F1: ''\n", "F1: \"\"\n", "F1: \"  \"\n", "F1: {}\n", "F1: []\n",
      "n:\n  F1:\n", "F1: [\n", "F1: \"unterminated\n", "---\n", "{}\n"
    ]
    texts.each do |text|
      message = refusal_for(text).message

      refute_includes message, "F1", text
      refute_includes message, "yes", text
      refute_includes message, "2026", text
      refute_includes message, "585", text
      refute_includes message, "sym", text
    end
  end

  BLANK_TEXTS = {
    "a_plain_nbsp_value" => "F1: \u00A0\n",
    "a_quoted_nbsp_value" => "F1: \"\u00A0\"\n",
    "an_escaped_nbsp_value" => "F1: \"\\_\"\n",
    "a_zero_width_space_value" => "F1: \u200B\n",
    "an_ideographic_space_value" => "F1: \u3000\n",
    "a_quoted_byte_order_mark_value" => "F1: \"\uFEFF\"\n",
    "a_mixed_space_and_format_value" => "F1: \"\u00A0\u200B \u3000\"\n",
    "a_nbsp_nested_value" => "n:\n  k: \"\u00A0\"\n",
    "a_nbsp_sequence_item" => "l:\n  - \"\u200B\"\n",
    "a_nbsp_only_key" => "\u00A0: paid\n"
  }.freeze

  BLANK_TEXTS.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}_as_an_empty_value") do
      assert_refused text, Corvid::Rcm::YamlTable::EMPTY_VALUE
    end
  end

  def test_yaml_table_refuses_a_value_with_visible_text_next_to_a_space_or_format_character_as_unclear
    assert_refused "F1: \"\u00A0paid\"\n", Corvid::Rcm::YamlTable::UNCLEAR_VALUE
  end

  def test_yaml_table_declares_a_positive_integer_max_depth_and_a_too_deep_message
    assert_kind_of Integer, Corvid::Rcm::YamlTable::MAX_DEPTH
    assert_equal 32, Corvid::Rcm::YamlTable::MAX_DEPTH
    assert_kind_of String, Corvid::Rcm::YamlTable::TOO_DEEP
  end

  def test_yaml_table_loads_a_table_nested_exactly_max_depth
    depth = Corvid::Rcm::YamlTable::MAX_DEPTH
    table = load_text("{k: " * depth + "v" + "}" * depth + "\n")

    node = table
    (depth - 1).times { node = node["k"] }
    assert_equal({ "k" => "v" }, node)
  end

  def test_yaml_table_refuses_a_table_nested_one_deeper_than_max_depth
    depth = Corvid::Rcm::YamlTable::MAX_DEPTH + 1

    assert_refused "{k: " * depth + "v" + "}" * depth + "\n", Corvid::Rcm::YamlTable::TOO_DEEP
  end

  def test_yaml_table_refuses_block_mappings_nested_one_deeper_than_max_depth
    depth = Corvid::Rcm::YamlTable::MAX_DEPTH + 1
    text = (0...depth).map { |i| "#{' ' * i}k:\n" }.join + "#{' ' * depth}v\n"

    assert_refused text, Corvid::Rcm::YamlTable::TOO_DEEP
  end

  def test_yaml_table_refuses_five_thousand_nested_flow_sequences_as_too_deep
    assert_refused "a: " + "[" * 5000 + "x" + "]" * 5000 + "\n", Corvid::Rcm::YamlTable::TOO_DEEP
  end

  def test_yaml_table_refuses_three_hundred_nested_block_mappings_as_too_deep
    text = (0...300).map { |i| "#{' ' * i}k:\n" }.join + "#{' ' * 300}v\n"

    assert_operator text.bytesize, :<, Corvid::Rcm::YamlTable::MAX_BYTES
    assert_refused text, Corvid::Rcm::YamlTable::TOO_DEEP
  end

  UNCLEAR_KEY_TEXTS = {
    "a_key_with_a_trailing_nbsp_beside_its_twin" => "F1: paid\nF1\u00A0: denied\n",
    "a_quoted_key_with_a_trailing_space_beside_its_twin" => "F1: paid\n\"F1 \": denied\n",
    "a_quoted_key_with_a_zero_width_space_beside_its_twin" => "F1: paid\n\"F1\u200B\": denied\n",
    "a_lone_key_with_a_leading_space" => "\" F1\": paid\n",
    "a_lone_key_with_a_leading_nbsp" => "\"\u00A0F1\": paid\n",
    "a_lone_key_with_an_inner_zero_width_space" => "\"F\u200B1\": paid\n",
    "a_lone_key_with_an_inner_byte_order_mark" => "\"F\uFEFF1\": paid\n",
    "a_nested_key_with_a_trailing_ideographic_space" => "n:\n  \"k\u3000\": v\n",
    "an_nfd_key_beside_an_nfc_key" => "\"cafe\u0301\": a\n\"caf\u00E9\": b\n",
    "a_lone_nfd_key" => "\"cafe\u0301\": a\n"
  }.freeze

  UNCLEAR_KEY_TEXTS.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}_as_an_unclear_key") do
      assert_refused text, Corvid::Rcm::YamlTable::UNCLEAR_KEY
    end
  end

  def test_yaml_table_loads_ascii_text_with_single_inner_spaces_and_refuses_a_non_ascii_key
    assert_equal({ "two words" => "x" }, load_text("two words: x\n"))
    assert_equal({ "F1" => "finalized paid" }, load_text("F1: finalized paid\n"))
    assert_refused "\"caf\u00E9\": y\n", Corvid::Rcm::YamlTable::UNCLEAR_KEY
  end

  {
    "a_next_line_character" => "F1: pa\u0085id\n",
    "a_line_separator" => "F1: pa\u2028id\n",
    "a_paragraph_separator" => "F1: pa\u2029id\n",
    "a_line_separator_in_a_comment" => "# note\u2028\nF1: paid\n",
    "a_lone_carriage_return" => "F1: paid\rF2: denied\r",
    "a_lone_carriage_return_mid_file" => "F1: paid\nF2: denied\rF3: x\n"
  }.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}_as_malformed") do
      assert_refused text, Corvid::Rcm::YamlTable::MALFORMED
    end
  end

  def test_yaml_table_still_loads_a_crlf_file_as_two_string_entries
    table = load_text("F1: paid\r\nF2: denied\r\n")

    assert_equal({ "F1" => "paid", "F2" => "denied" }, table)
    assert table.values.all?(String)
  end

  def test_yaml_table_refuses_a_path_that_is_not_a_string_as_unreadable_without_a_cause
    [ nil, 42, :sym ].each do |path|
      error = assert_raises(ArgumentError, path.inspect) { Corvid::Rcm::YamlTable.load_file(path) }

      assert_equal Corvid::Rcm::YamlTable::UNREADABLE, error.message
      assert_nil error.cause, path.inspect
    end
  end

  def test_yaml_table_refuses_a_path_with_a_nul_byte_as_unreadable_without_a_cause
    error = assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file("corvid-syn\0path.yml") }

    assert_equal Corvid::Rcm::YamlTable::UNREADABLE, error.message
    assert_nil error.cause
  end

  def test_yaml_table_loads_from_a_pathname
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write("F1: paid\n")
      file.flush

      assert_equal({ "F1" => "paid" }, Corvid::Rcm::YamlTable.load_file(Pathname.new(file.path)))
    end
  end

  def test_yaml_table_counts_sequences_toward_max_depth
    depth = Corvid::Rcm::YamlTable::MAX_DEPTH
    fits = "a: " + "[" * (depth - 1) + "x" + "]" * (depth - 1) + "\n"
    too_deep = "a: " + "[" * depth + "x" + "]" * depth + "\n"

    assert_kind_of Hash, load_text(fits)
    assert_refused too_deep, Corvid::Rcm::YamlTable::TOO_DEEP
  end

  def test_yaml_table_refuses_a_blank_key_before_judging_it_unclear
    assert_refused "\"\u200B\": paid\n", Corvid::Rcm::YamlTable::EMPTY_VALUE
  end

  def test_yaml_table_refusal_carries_no_cause_when_the_caller_is_inside_a_rescue
    missing = File.join(Dir.tmpdir, "corvid-syn-missing-#{Process.pid}-#{rand(1_000_000)}.yml")
    errors = []

    begin
      raise "outer SYN-SECRET"
    rescue => outer
      errors << assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(missing) }
      Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
        file.write("F1: yes\n")
        file.flush
        errors << assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(file.path) }
      end
      assert_equal "outer SYN-SECRET", outer.message
    end

    assert_equal 2, errors.size
    errors.each { |error| assert_nil error.cause }
  end

  def test_yaml_table_loads_a_nested_sequence_of_mappings_with_every_node_frozen
    table = load_text("n:\n  k:\n    - a\n    - b: c\n")

    assert_equal({ "n" => { "k" => [ "a", { "b" => "c" } ] } }, table)
    seen = 0
    each_leaf_and_container(table) do |node|
      seen += 1
      assert node.frozen?, node.inspect
      assert [ String, Hash, Array ].any? { |type| node.is_a?(type) }, node.inspect
    end
    assert_operator seen, :>=, 8
  end

  def test_yaml_table_new_refusal_messages_name_no_key_or_value
    texts = BLANK_TEXTS.values + UNCLEAR_KEY_TEXTS.values + [
      "F1: pa\u2028id\n", "F1: paid\rF2: denied\r",
      "F1: " + "[" * 5000 + "x" + "]" * 5000 + "\n"
    ]
    texts.each do |text|
      message = refusal_for(text).message

      refute_includes message, "F1", text
      refute_includes message, "paid", text
      refute_includes message, "denied", text
      refute_includes message, "caf", text
    end
    [ Corvid::Rcm::YamlTable::TOO_DEEP, Corvid::Rcm::YamlTable::UNCLEAR_KEY ].each do |message|
      refute_includes message, "F1"
      refute_includes message, "\u00A0"
    end
  end

  UNCLEAR_VALUE_TEXTS = {
    "a_combining_grapheme_joiner" => "F1: \"\\u034F\"\n",
    "a_plain_hangul_filler" => "F1: \u3164\n",
    "a_plain_braille_blank" => "F1: \u2800\n",
    "a_variation_selector" => "F1: \"\\uFE0F\"\n",
    "a_combining_acute" => "F1: \"\\u0301\"\n",
    "a_nul_escape" => "F1: \"\\0\"\n",
    "a_c0_control_escape" => "F1: \"\\x01\"\n",
    "an_escape_control_escape" => "F1: \"\\e\"\n",
    "a_delete_control_escape" => "F1: \"\\x7F\"\n",
    "a_trailing_space" => "F1: \"paid \"\n",
    "a_leading_space" => "F1: \" paid\"\n",
    "a_doubled_inner_space" => "F1: \"pa  id\"\n",
    "an_inner_tab" => "F1: \"pa\\tid\"\n",
    "a_trailing_zero_width_space" => "F1: \"paid\\u200B\"\n",
    "a_plain_trailing_nbsp" => "F1: paid\u00A0\n",
    "a_bidi_override" => "F1: \"\\u202Edenied\"\n",
    "an_nfc_accented_letter" => "F1: \"caf\\u00E9\"\n",
    "an_nfd_accented_letter" => "F1: \"cafe\\u0301\"\n",
    "a_sequence_item_with_a_zero_width_space" => "l: [\"a\\u200B\", a]\n",
    "a_block_scalar_with_extra_trailing_newlines" => "F1: |+\n  paid\n\n",
    "a_nested_value_with_a_hangul_filler" => "n:\n  k: \"\\u3164\"\n"
  }.freeze

  UNCLEAR_VALUE_TEXTS.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}_as_an_unclear_value") do
      assert_refused text, Corvid::Rcm::YamlTable::UNCLEAR_VALUE
    end
  end

  UNCLEAR_KEY_ALLOWLIST_TEXTS = {
    "a_lone_plain_hangul_filler_key" => "\u3164: paid\n",
    "a_key_with_a_combining_grapheme_joiner" => "F1: paid\n\"F1\\u034F\": denied\n",
    "a_key_with_a_variation_selector" => "F1: paid\n\"F1\\uFE0F\": denied\n",
    "a_key_with_a_trailing_hangul_filler" => "F1: paid\nF1\u3164: denied\n",
    "a_key_with_a_nul_escape" => "F1: paid\n\"F1\\0\": denied\n",
    "a_fullwidth_key_beside_its_ascii_twin" => "F1: paid\n\uFF261: denied\n",
    "a_key_with_a_line_separator_escape" => "F1: paid\n\"F\\L1\": denied\n",
    "an_nfc_accented_key" => "\"caf\\u00E9\": y\n"
  }.freeze

  UNCLEAR_KEY_ALLOWLIST_TEXTS.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}_as_an_unclear_key") do
      assert_refused text, Corvid::Rcm::YamlTable::UNCLEAR_KEY
    end
  end

  def test_yaml_table_declares_an_unclear_value_message_naming_no_text
    assert_kind_of String, Corvid::Rcm::YamlTable::UNCLEAR_VALUE
    refute_equal Corvid::Rcm::YamlTable::UNCLEAR_KEY, Corvid::Rcm::YamlTable::UNCLEAR_VALUE
  end

  def test_yaml_table_loads_printable_ascii_lines_and_a_block_scalar_with_one_trailing_newline
    assert_equal({ "F1" => "yes\n" }, load_text("F1: |\n  yes\n"))
    assert_equal({ "F1" => "a b\nc d\n" }, load_text("F1: |\n  a b\n  c d\n"))
    assert_equal({ "F1" => "a!~ b" }, load_text("F1: 'a!~ b'\n"))
  end

  def test_yaml_table_refuses_a_plain_scalar_written_across_source_lines_as_folded
    [ "F1: paid\n F2:denied\n", "F1: paid\n  more\n" ].each do |text|
      assert_refused text, Corvid::Rcm::YamlTable::FOLDED_PLAIN
    end
  end

  def test_yaml_table_refuses_a_quoted_scalar_that_spans_lines
    assert_refused "F1: \"paid\n  more\"\n", Corvid::Rcm::YamlTable::NOT_AS_WRITTEN
  end

  def test_yaml_table_refuses_a_folded_block_scalar_as_not_as_written
    assert_refused "F1: >\n  paid\n", Corvid::Rcm::YamlTable::NOT_AS_WRITTEN
  end

  NOT_AS_WRITTEN_TEXTS = {
    "a_single_quoted_scalar_spanning_lines" => "F1: 'paid\n  more'\n",
    "a_double_quoted_hex_escape_value" => "F1: \"\\x46\\x31\"\n",
    "a_double_quoted_unicode_escape_value" => "F1: \"\\u0041\"\n",
    "a_double_quoted_escaped_backslash_value" => "F1: \"a\\\\b\"\n",
    "a_single_quoted_doubled_quote_value" => "F1: 'it''s'\n",
    "a_double_quoted_hex_escape_key" => "\"\\x46\\x31\": paid\n",
    "a_nested_folded_block_scalar" => "n:\n  k: >\n    paid\n",
    "a_sequence_item_spanning_lines" => "l:\n  - \"a\n    b\"\n"
  }.freeze

  NOT_AS_WRITTEN_TEXTS.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}_as_not_as_written") do
      assert_refused text, Corvid::Rcm::YamlTable::NOT_AS_WRITTEN
    end
  end

  def test_yaml_table_still_loads_a_single_line_quoted_scalar_without_escapes_and_a_literal_block
    assert_equal({ "F1" => "a b", "F2" => "c d", "F3" => "x\n" },
                 load_text("F1: \"a b\"\nF2: 'c d'\nF3: |\n  x\n"))
  end

  NON_ASCII_TEXTS = {
    "a_bom_at_the_start_of_line_two" => "denied:\n\uFEFFpaid: F1\nother: F2\n",
    "a_bom_hiding_a_duplicate_key" => "a: x\nb:\n\uFEFFa: y\n",
    "a_bom_after_a_document_marker" => "---\n\uFEFFF1: paid\n",
    "a_bom_at_the_end_of_the_file" => "F1: paid\n\uFEFF",
    "a_bom_before_a_comment_line" => "F1: paid\n\uFEFF# note\nF2: denied\n",
    "a_bom_inside_a_multi_line_flow_sequence" => "l: [a,\n\uFEFFb]\n",
    "a_bidi_override_in_a_comment" => "a: b # \u202E x\n",
    "an_accented_letter_in_a_comment" => "a: b # caf\u00E9\n"
  }.freeze

  NON_ASCII_TEXTS.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}_as_non_ascii") do
      assert_refused text, Corvid::Rcm::YamlTable::NON_ASCII
    end
  end

  def test_yaml_table_loads_a_leading_bom_before_ascii_text_with_tabs_in_a_comment
    assert_equal({ "F1" => "paid" }, load_text("\uFEFFF1: paid # a\tb\r\n"))
  end

  KEY_WITH_LF_TEXTS = {
    "a_double_quoted_key_holding_lf_beside_its_twin" => "\"F1\\n\": x\nF1: y\n",
    "a_literal_block_key_holding_lf_beside_its_twin" => "? |\n  F1\n: x\nF1: y\n"
  }.freeze

  KEY_WITH_LF_TEXTS.each do |label, text|
    define_method("test_yaml_table_refuses_#{label}_as_an_unclear_key") do
      assert_refused text, Corvid::Rcm::YamlTable::UNCLEAR_KEY
    end
  end

  def test_yaml_table_round_four_refusal_messages_name_no_key_or_value
    texts = NOT_AS_WRITTEN_TEXTS.values + NON_ASCII_TEXTS.values + KEY_WITH_LF_TEXTS.values + [
      "F1: >\n  paid\n", "F1: \"paid\n  more\"\n"
    ]
    texts.each do |text|
      message = refusal_for(text).message

      refute_includes message, "F1", text
      refute_includes message, "paid", text
      refute_includes message, "denied", text
      refute_includes message, "caf", text
    end
    [ Corvid::Rcm::YamlTable::NOT_AS_WRITTEN, Corvid::Rcm::YamlTable::NON_ASCII ].each do |message|
      refute_includes message, "F1"
      refute_includes message, "\uFEFF"
    end
    refute_equal Corvid::Rcm::YamlTable::NOT_AS_WRITTEN, Corvid::Rcm::YamlTable::NON_ASCII
  end

  def test_yaml_table_refuses_a_utf16_or_utf32_path_as_unreadable_without_a_cause
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write("F1: paid\n")
      file.flush

      [ "UTF-16LE", "UTF-32LE" ].each do |encoding|
        error = assert_raises(ArgumentError, encoding) do
          Corvid::Rcm::YamlTable.load_file(file.path.encode(encoding))
        end

        assert_equal Corvid::Rcm::YamlTable::UNREADABLE, error.message, encoding
        assert_nil error.cause, encoding
      end
    end
  end

  def test_yaml_table_loads_utf8_strings_when_the_default_internal_encoding_is_set
    previous = Encoding.default_internal
    Dir.mktmpdir("corvid-syn-enc-") do |dir|
      good = File.join(dir, "good.yml")
      wide = File.join(dir, "wide.yml")
      File.binwrite(good, "F1: paid\n")
      File.binwrite(wide, "F1: \"\u4E2D\"\n")
      begin
        silently { Encoding.default_internal = "ISO-8859-1" }

        table = Corvid::Rcm::YamlTable.load_file(good)
        assert_equal({ "F1" => "paid" }, table)
        assert_equal Encoding::UTF_8, table.keys.first.encoding
        assert_equal Encoding::UTF_8, table.values.first.encoding

        error = assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(wide) }
        assert_equal Corvid::Rcm::YamlTable::UNCLEAR_VALUE, error.message
        assert_nil error.cause
      ensure
        silently { Encoding.default_internal = previous }
      end
    end
  end

  def test_yaml_table_loads_utf8_strings_and_refuses_a_retyped_scalar_under_a_utf16_default_internal
    previous = Encoding.default_internal
    Dir.mktmpdir("corvid-syn-enc16-") do |dir|
      good = File.join(dir, "good.yml")
      retyped = File.join(dir, "retyped.yml")
      File.binwrite(good, "F1: paid\n")
      File.binwrite(retyped, "F1: yes\n")
      begin
        silently { Encoding.default_internal = Encoding::UTF_16LE }

        table = Corvid::Rcm::YamlTable.load_file(good)
        assert_equal({ "F1" => "paid" }, table)
        assert_equal Encoding::UTF_8, table.keys.first.encoding
        assert_equal Encoding::UTF_8, table.values.first.encoding
        assert table.keys.first.frozen?
        assert table.values.first.frozen?

        error = assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(retyped) }
        assert_equal Corvid::Rcm::YamlTable::PLAIN_SCALAR_RETYPED, error.message
        assert_nil error.cause
      ensure
        silently { Encoding.default_internal = previous }
      end
    end
  end

  class SynPath < String; end

  def test_yaml_table_accepts_a_string_subclass_path
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.write("F1: paid\n")
      file.flush

      assert_equal({ "F1" => "paid" }, Corvid::Rcm::YamlTable.load_file(SynPath.new(file.path)))
    end
  end

  def test_yaml_table_refuses_a_fifo_promptly_as_unreadable
    skip "no mkfifo" unless File.respond_to?(:mkfifo)

    Dir.mktmpdir("corvid-syn-fifo-") do |dir|
      fifo = File.join(dir, "table.yml")
      File.mkfifo(fifo)

      error = Timeout.timeout(5) { assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file(fifo) } }

      assert_equal Corvid::Rcm::YamlTable::UNREADABLE, error.message
      assert_nil error.cause
    end
  end

  def test_yaml_table_refuses_dev_zero_as_unreadable
    skip "no /dev/zero" unless File.exist?("/dev/zero")

    error = Timeout.timeout(5) { assert_raises(ArgumentError) { Corvid::Rcm::YamlTable.load_file("/dev/zero") } }

    assert_equal Corvid::Rcm::YamlTable::UNREADABLE, error.message
    assert_nil error.cause
  end

  def test_yaml_table_declares_max_bytes_and_a_too_large_message
    assert_kind_of Integer, Corvid::Rcm::YamlTable::MAX_BYTES
    assert_equal 65_536, Corvid::Rcm::YamlTable::MAX_BYTES
    assert_kind_of String, Corvid::Rcm::YamlTable::TOO_LARGE
  end

  def test_yaml_table_loads_a_file_of_exactly_max_bytes_and_refuses_one_byte_more
    max = Corvid::Rcm::YamlTable::MAX_BYTES
    base = "F1: paid\n"
    exact = base + "# " + "x" * (max - base.bytesize - 3) + "\n"
    over = exact + "\n"
    assert_equal max, exact.bytesize

    assert_equal({ "F1" => "paid" }, load_text(exact))
    assert_refused over, Corvid::Rcm::YamlTable::TOO_LARGE
  end

  def test_yaml_table_refuses_a_forty_thousand_deep_flow_sequence_as_too_large_promptly
    text = "[" * 40_000 + "]" * 40_000 + "\n"
    assert_equal 80_001, text.bytesize

    Timeout.timeout(5) { assert_refused text, Corvid::Rcm::YamlTable::TOO_LARGE }
  end

  def test_yaml_table_refuses_a_yaml_or_tag_directive_as_malformed
    [ "%YAML 1.2\n---\nF1: paid\n", "%TAG !s! tag:example.com,2026:\n---\nF1: paid\n" ].each do |text|
      assert_refused text, Corvid::Rcm::YamlTable::MALFORMED
    end
  end

  def test_yaml_table_loads_a_file_with_a_leading_byte_order_mark
    assert_equal({ "F1" => "paid" }, load_text("\uFEFFF1: paid\n"))
  end

  def test_yaml_table_returns_only_utf8_strings_in_a_nested_table
    table = load_text("F1: paid\nn:\n  k: v w\n  l:\n    - a\n    - b: c\nblock: |\n  yes\n")

    seen = 0
    each_leaf_and_container(table) do |node|
      next unless node.is_a?(String)

      seen += 1
      assert_equal Encoding::UTF_8, node.encoding, node.inspect
    end
    assert_operator seen, :>=, 10
  end

  def test_yaml_table_newest_refusal_messages_name_no_key_or_value
    texts = UNCLEAR_VALUE_TEXTS.values + UNCLEAR_KEY_ALLOWLIST_TEXTS.values + [
      "F1: paid\n F2:denied\n", "F1: paid\n  more\n",
      "%YAML 1.2\n---\nF1: paid\n", "F1: paid\n" + "# " + "x" * 70_000 + "\n"
    ]
    texts.each do |text|
      message = refusal_for(text).message

      refute_includes message, "F1", text
      refute_includes message, "F2", text
      refute_includes message, "paid", text
      refute_includes message, "denied", text
      refute_includes message, "caf", text
    end
  end

  def test_yaml_table_loads_quoted_scalars_after_a_leading_bom_in_a_crlf_file
    assert_equal({ "F1" => "paid", "F2" => "a b", "l" => [ "x y" ] },
                 load_text("\uFEFF\"F1\": 'paid'\r\nF2: \"a b\"\r\nl: [\"x y\"]\r\n"))
  end

  def test_yaml_table_refuses_an_escape_in_a_quoted_scalar_after_a_leading_bom_in_a_crlf_file
    assert_refused "\uFEFF\"F1\": \"p\\x61id\"\r\n", Corvid::Rcm::YamlTable::NOT_AS_WRITTEN
  end

  private

  def silently
    verbose = $VERBOSE
    $VERBOSE = nil
    yield
  ensure
    $VERBOSE = verbose
  end

  def load_text(text)
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.binmode
      file.write(text.b)
      file.flush

      Corvid::Rcm::YamlTable.load_file(file.path)
    end
  end

  def refusal_for(text)
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.binmode
      file.write(text.b)
      file.flush

      assert_raises(ArgumentError, text) { Corvid::Rcm::YamlTable.load_file(file.path) }
    end
  end

  def assert_refused(text, expected_message)
    Tempfile.create([ "corvid-yaml-table-", ".yml" ]) do |file|
      file.binmode
      file.write(text.b)
      file.flush

      error = assert_raises(ArgumentError, text) { Corvid::Rcm::YamlTable.load_file(file.path) }
      assert_equal expected_message, error.message
      assert_nil error.cause, text
    end
  end

  def each_leaf_and_container(node, &block)
    block.call(node)
    case node
    when Hash
      node.each do |key, value|
        block.call(key)
        each_leaf_and_container(value, &block)
      end
    when Array
      node.each { |item| each_leaf_and_container(item, &block) }
    end
  end
end
