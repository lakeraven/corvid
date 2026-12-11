# frozen_string_literal: true

require "pathname"
require "tempfile"
require "test_helper"

class Corvid::PiksTest < ActiveSupport::TestCase
  ADAPTER_GLOB = File.expand_path("../../lib/corvid/adapters/*.rb", __dir__)
  EXPECTED_CLASSIFICATION_PATH =
    File.expand_path("../../lib/corvid/data/piks_classification.yml", __dir__).freeze

  UNCLASSIFIED_FILE = 99_999_001

  SYNTHETIC_ENTRIES = {
    "1001" => { "name" => "SYNTH_PATIENT", "category" => "P", "basis" => "Synthetic unit-test patient file." },
    "2001" => { "name" => "SYNTH_INSTITUTION", "category" => "I", "basis" => "Synthetic unit-test institution file." },
    "3001" => { "name" => "SYNTH_KNOWLEDGE", "category" => "K", "basis" => "Synthetic unit-test knowledge file." },
    "4001" => { "name" => "SYNTH_SYSTEM", "category" => "S", "basis" => "Synthetic unit-test system file." },
    "5001.07" => { "name" => "SYNTH_SUBFILE", "category" => "P", "basis" => "Synthetic unit-test subfile." }
  }.freeze

  def synthetic_piks
    Corvid::Piks.new(SYNTHETIC_ENTRIES)
  end

  # -- Constants ----------------------------------------------------------------

  test "CATEGORIES maps PIKS codes to display names and is frozen" do
    expected = {
      "P" => "Patient",
      "I" => "Institution",
      "K" => "Knowledge",
      "S" => "System"
    }
    assert_equal expected, Corvid::Piks::CATEGORIES
    assert_predicate Corvid::Piks::CATEGORIES, :frozen?
  end

  test "REVIEW_BOUNDARIES lists S->P and K->P and is frozen" do
    assert_equal %w[S->P K->P], Corvid::Piks::REVIEW_BOUNDARIES
    assert_predicate Corvid::Piks::REVIEW_BOUNDARIES, :frozen?
  end

  test "CLASSIFICATION_PATH points at the shipped YAML file" do
    assert_equal EXPECTED_CLASSIFICATION_PATH, Corvid::Piks::CLASSIFICATION_PATH
    assert Pathname.new(Corvid::Piks::CLASSIFICATION_PATH).absolute?
  end

  test "UnclassifiedFileError is a StandardError subclass" do
    assert_operator Corvid::Piks::UnclassifiedFileError, :<, StandardError
  end

  # -- category -----------------------------------------------------------------

  test "category accepts Integer and numeric String for the same file" do
    piks = synthetic_piks
    assert_equal "P", piks.category(1001)
    assert_equal "P", piks.category("1001")
  end

  test "category accepts FileMan decimal file numbers" do
    piks = synthetic_piks
    assert_equal "P", piks.category("5001.07")
    assert_equal "P", piks.category(5001.07)
  end

  test "category raises UnclassifiedFileError for a file not in the table" do
    piks = synthetic_piks
    err = assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(UNCLASSIFIED_FILE) }
    assert_match(/could not be determined/i, err.message)
    assert_match(/#{UNCLASSIFIED_FILE}/, err.message)
  end

  test "category raises UnclassifiedFileError for nil empty and whitespace-only values" do
    piks = synthetic_piks
    [ nil, "", "  " ].each do |value|
      err = assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(value) }
      assert_match(/could not be determined/i, err.message)
      assert_includes err.message, value.inspect
    end
  end

  test "category raises UnclassifiedFileError for non-numeric file labels" do
    piks = synthetic_piks
    err = assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category("SYNTH_LABEL") }
    assert_match(/could not be determined/i, err.message)
    assert_includes err.message, "SYNTH_LABEL"
  end

  test "category raises UnclassifiedFileError for negative file numbers" do
    piks = synthetic_piks
    err = assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(-1) }
    assert_match(/could not be determined/i, err.message)
    assert_includes err.message, "-1"
  end

  test "category rejects strings that are not exactly a FileMan file number" do
    piks = synthetic_piks
    [
      " 1001", "1001 ", "1001\n", "1001abc", "1001; x", "01001", "1001.", ".07"
    ].each do |label|
      assert_raises(Corvid::Piks::UnclassifiedFileError, "expected UnclassifiedFileError for #{label.inspect}") do
        piks.category(label)
      end
    end
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(1001.0) }
  end

  test "category rejects lookup strings that are not canonical FileMan file numbers" do
    piks = synthetic_piks
    %w[01001 5001.070].each do |label|
      assert_raises(Corvid::Piks::UnclassifiedFileError, "expected UnclassifiedFileError for #{label.inspect}") do
        piks.category(label)
      end
    end
  end

  test "category and verify_access fail closed on unusable encoded strings without Encoding errors" do
    piks = synthetic_piks
    invalid_utf8_file = "10\xff01".dup.force_encoding("UTF-8")
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(invalid_utf8_file) }
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category("1001".encode("UTF-16LE")) }

    errors = piks.verify_access("synthetic_op" => [ "\xff".dup.force_encoding("UTF-8") ])
    refute_empty errors
  end

  test "category returns a frozen string that cannot mutate the classification table" do
    assert_predicate Corvid::Piks.default.category(19), :frozen?
    piks = Corvid::Piks.new(SYNTHETIC_ENTRIES.transform_values { |e| e.transform_values(&:dup) })
    assert_predicate piks.category(1001), :frozen?
    begin
      piks.category(4001).replace("P")
    rescue FrozenError
      # expected when the category string is frozen
    end
    assert piks.review_boundary?(4001, 1001)
  end

  # -- boundary -----------------------------------------------------------------

  test "boundary joins categories with an arrow" do
    piks = synthetic_piks
    assert_equal "P->I", piks.boundary("1001", "2001")
    assert_equal "S->P", piks.boundary(4001, 1001)
  end

  test "boundary raises UnclassifiedFileError when either endpoint is unclassified" do
    piks = synthetic_piks
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.boundary("1001", UNCLASSIFIED_FILE) }
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.boundary(UNCLASSIFIED_FILE, "1001") }
  end

  # -- review_boundary? ---------------------------------------------------------

  test "review_boundary? is true for S->P and K->P crossings" do
    piks = synthetic_piks
    assert piks.review_boundary?("4001", "1001")
    assert piks.review_boundary?("3001", "1001")
  end

  test "review_boundary? is false for other classified crossings" do
    piks = synthetic_piks
    refute piks.review_boundary?("1001", "2001")
    refute piks.review_boundary?("1001", "3001")
    refute piks.review_boundary?("2001", "1001")
    refute piks.review_boundary?("1001", "1001")
  end

  test "review_boundary? raises when either endpoint is unclassified" do
    piks = synthetic_piks
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.review_boundary?("1001", UNCLASSIFIED_FILE) }
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.review_boundary?(UNCLASSIFIED_FILE, "1001") }
  end

  # -- verify_access ------------------------------------------------------------

  test "verify_access returns empty array when every declared file is classified" do
    piks = synthetic_piks
    map = {
      "synthetic_find" => [ 1001, 2001 ],
      synthetic_search: [ 3001 ]
    }
    assert_equal [], piks.verify_access(map)
  end

  test "verify_access returns one error per unclassified file access" do
    piks = synthetic_piks
    errors = piks.verify_access(
      "synthetic_lookup" => [ 1001, UNCLASSIFIED_FILE ],
      synthetic_other: [ UNCLASSIFIED_FILE ]
    )
    assert_equal 2, errors.size
    errors.each { |msg| assert_match(/could not be determined/i, msg) }
    assert(errors.any? { |msg| msg.include?("synthetic_lookup") && msg.include?(UNCLASSIFIED_FILE.to_s) })
    assert(errors.any? { |msg| msg.include?("synthetic_other") && msg.include?(UNCLASSIFIED_FILE.to_s) })
  end

  test "verify_access fails closed when access_map is nil" do
    piks = synthetic_piks
    errors = piks.verify_access(nil)
    refute_empty errors
    assert(errors.all? { |msg| msg.match?(/could not be determined/i) })
  end

  test "verify_access fails closed when access_map is not a Hash" do
    piks = synthetic_piks
    errors = piks.verify_access([ "not", "a", "hash" ])
    refute_empty errors
    assert(errors.all? { |msg| msg.match?(/could not be determined/i) })
  end

  test "verify_access fails closed for an empty Hash" do
    piks = synthetic_piks
    errors = piks.verify_access({})
    refute_empty errors
    assert(errors.all? { |msg| msg.match?(/could not be determined/i) })
  end

  test "verify_access reports exactly one error for nil non-Hash and empty access maps" do
    piks = synthetic_piks
    [ [ nil, 1 ], [ [ "not", "a", "hash" ], 1 ], [ {}, 1 ] ].each do |access_map, expected_size|
      errors = piks.verify_access(access_map)
      assert_equal expected_size, errors.size,
                   "expected #{expected_size} error(s) for access_map #{access_map.inspect}"
      assert_match(/could not be determined/i, errors.first)
    end
  end

  test "verify_access fails closed when operation name is nil empty or whitespace-only" do
    piks = synthetic_piks
    [ nil, "", "  " ].each do |operation|
      errors = piks.verify_access(operation => [ 1001 ])
      refute_empty errors, "expected errors for operation #{operation.inspect}"
      assert(
        errors.all? { |msg| msg.match?(/could not be determined/i) },
        "expected could-not-be-determined messages for operation #{operation.inspect}"
      )
    end
  end

  test "verify_access fails closed for Unicode whitespace and blank Symbols as operation names" do
    piks = synthetic_piks
    [
      [ "\u00A0", [ 1001 ] ],
      [ :"", [ 1001 ] ],
      [ :" ", [ 1001 ] ]
    ].each do |operation, files|
      errors = piks.verify_access(operation => files)
      refute_empty errors, "expected errors for operation #{operation.inspect}"
      assert(
        errors.all? { |msg| msg.match?(/could not be determined/i) },
        "expected could-not-be-determined messages for operation #{operation.inspect}"
      )
    end
  end

  test "verify_access messages never end with an empty subject" do
    piks = synthetic_piks
    [ { nil => nil }, { nil => [] } ].each do |access_map|
      errors = piks.verify_access(access_map)
      refute_empty errors
      errors.each do |msg|
        refute_match(/for\s*\z/, msg, "message must not end with an empty subject: #{msg.inspect}")
      end
    end
  end

  test "verify_access fails closed when an operation value is nil not an Array or empty" do
    piks = synthetic_piks
    %w[synthetic_nil synthetic_scalar synthetic_empty].zip([ nil, "not-an-array", [] ]).each do |op, value|
      errors = piks.verify_access(op => value)
      refute_empty errors, "expected errors for #{op} => #{value.inspect}"
      assert(errors.any? { |msg| msg.include?(op) && msg.match?(/could not be determined/i) })
    end
  end

  test "verify_access! raises UnclassifiedFileError listing problems unless the map is clean" do
    piks = synthetic_piks
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.verify_access!(nil) }

    dirty = { synthetic_bad: [ UNCLASSIFIED_FILE ] }
    err = assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.verify_access!(dirty) }
    assert_match(/could not be determined/i, err.message)
    assert_includes err.message, UNCLASSIFIED_FILE.to_s
  end

  test "verify_access! returns without raising on a clean map" do
    piks = synthetic_piks
    assert_nothing_raised do
      piks.verify_access!("synthetic_clean" => [ 1001, 2001 ])
    end
  end

  # -- table errors -------------------------------------------------------------

  test "errors is empty for a valid synthetic table" do
    assert_equal [], synthetic_piks.errors
  end

  test "errors reports invalid categories names basis and file keys" do
    bad = Corvid::Piks.new(
      "not-a-file" => { "name" => "BAD_KEY", "category" => "P", "basis" => "Synthetic basis." },
      "6001" => { "name" => "", "category" => "P", "basis" => "Synthetic basis." },
      "6002" => { "name" => "NO_BASIS", "category" => "P", "basis" => "   " },
      "6003" => { "name" => "LOWER", "category" => "p", "basis" => "Synthetic basis." },
      "6004" => { "name" => "NIL_CAT", "category" => nil, "basis" => "Synthetic basis." },
      "6005" => { "name" => "WRONG_CAT", "category" => "X", "basis" => "Synthetic basis." }
    )
    refute_empty bad.errors
    bad.errors.each { |msg| refute_empty msg }
    %w[not-a-file 6001 6002 6003 6004 6005].each do |key|
      assert(
        bad.errors.any? { |msg| msg.include?(key) },
        "expected an error mentioning #{key.inspect}"
      )
    end
  end

  test "invalid table entries are never classified" do
    bad = Corvid::Piks.new(
      "not-a-file" => { "name" => "BAD_KEY", "category" => "P", "basis" => "Synthetic basis." },
      "6001" => { "name" => "", "category" => "P", "basis" => "Synthetic basis." },
      "6002" => { "name" => "NO_BASIS", "category" => "P", "basis" => "   " },
      "6003" => { "name" => "LOWER", "category" => "p", "basis" => "Synthetic basis." },
      "6004" => { "name" => "NIL_CAT", "category" => nil, "basis" => "Synthetic basis." },
      "6005" => { "name" => "WRONG_CAT", "category" => "X", "basis" => "Synthetic basis." }
    )
    %w[6001 6002 6003 6004 6005].each do |file_key|
      assert_raises(Corvid::Piks::UnclassifiedFileError, "expected #{file_key} to be unclassified") do
        bad.category(file_key)
      end
    end
  end

  test "table keys must be strings not integers" do
    basis = "Synthetic unit-test basis."
    mixed = Corvid::Piks.new(
      1001 => { "name" => "INT_KEY", "category" => "P", "basis" => basis },
      "2001" => { "name" => "STR_KEY", "category" => "I", "basis" => basis }
    )
    assert(
      mixed.errors.any? { |msg| msg.include?("1001") },
      "expected an error mentioning integer key 1001"
    )
    assert_raises(Corvid::Piks::UnclassifiedFileError) { mixed.category(1001) }
    assert_raises(Corvid::Piks::UnclassifiedFileError) { mixed.category("1001") }
    assert_equal "I", mixed.category("2001")
  end

  test "errors reports empty and non-Hash tables without raising on new" do
    empty = Corvid::Piks.new({})
    refute_empty empty.errors

    assert_nothing_raised do
      non_hash = Corvid::Piks.new("not-a-hash")
      refute_empty non_hash.errors
    end
  end

  test "table keys must be canonical FileMan numbers not alternate spellings" do
    basis = "Synthetic unit-test basis."
    entry = ->(name) { { "name" => name, "category" => "P", "basis" => basis } }
    noncanonical = Corvid::Piks.new(
      "02" => entry.call("LEADING_ZERO"),
      "2.0" => entry.call("TRAILING_DECIMAL_ZERO"),
      "5001.10" => entry.call("TRAILING_FRACTION_ZERO"),
      "007" => entry.call("LEADING_ZEROS"),
      "2" => entry.call("CANONICAL_TWO")
    )
    noncanonical_keys = %w[02 2.0 5001.10 007]
    noncanonical_keys.each do |key|
      assert(
        noncanonical.errors.any? { |msg| msg.include?(key) },
        "expected an error naming non-canonical key #{key.inspect}"
      )
      assert_raises(Corvid::Piks::UnclassifiedFileError) { noncanonical.category(key) }
    end
    assert_equal "P", noncanonical.category(2)
    assert_equal "P", noncanonical.category("2")
  end

  # -- load ---------------------------------------------------------------------

  test "load reports duplicate YAML keys and leaves every lookup unclassified" do
    yaml = <<~YAML
      files:
        "1001":
          name: SYNTH_PATIENT
          category: P
          basis: Synthetic duplicate-key patient entry.
        "1001":
          name: SYNTH_SYSTEM
          category: S
          basis: Synthetic duplicate-key system entry.
    YAML
    path = write_piks_yaml(yaml)
    piks = assert_nothing_raised { Corvid::Piks.load(path) }
    refute_empty piks.errors
    assert(
      piks.errors.any? { |msg| msg.include?("1001") && msg.match?(/duplicate/i) },
      "expected an error mentioning 1001 and duplicate: #{piks.errors.inspect}"
    )
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(1001) }
  end

  test "load fails closed on a missing file without raising" do
    missing = File.join(Dir.tmpdir, "corvid-piks-missing-#{Process.pid}.yml")
    piks = assert_nothing_raised { Corvid::Piks.load(missing) }
    refute_empty piks.errors
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(1001) }
  end

  test "load fails closed on unparseable YAML without raising" do
    path = write_piks_yaml("files: [")
    piks = assert_nothing_raised { Corvid::Piks.load(path) }
    refute_empty piks.errors
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(1001) }
  end

  test "load fails closed on a YAML merge key inside an entry for file 1001" do
    yaml = <<~YAML
      files:
        "1001":
          name: SYNTH
          category: P
          basis: Synthetic.
          <<: { category: S }
    YAML
    assert_load_fails_closed_on_yaml(yaml)
  end

  test "load fails closed on a YAML merge key at the files level after a P entry for 1001" do
    yaml = <<~YAML
      files:
        "1001":
          name: SYNTH
          category: P
          basis: Synthetic.
        <<: { "1001": { name: SYNTH_S, category: S, basis: Synthetic override. } }
    YAML
    assert_load_fails_closed_on_yaml(yaml)
  end

  test "load fails closed on a top-level YAML merge key alongside a files block for 1001" do
    yaml = <<~YAML
      <<: { files: { "1001": { name: SYNTH_S, category: S, basis: Synthetic. } } }
      files:
        "1001":
          name: SYNTH
          category: P
          basis: Synthetic.
    YAML
    assert_load_fails_closed_on_yaml(yaml)
  end

  test "load fails closed on a tagged YAML key after a P entry for 1001" do
    yaml = <<~YAML
      files:
        "1001":
          name: SYNTH
          category: P
          basis: Synthetic.
        !binary "MTAwMQ==":
          name: SYNTH_S
          category: S
          basis: Synthetic tagged-key entry.
    YAML
    assert_load_fails_closed_on_yaml(yaml)
  end

  test "load fails closed on a tagged inner YAML key inside the entry for 1001" do
    yaml = <<~YAML
      files:
        "1001":
          name: A
          category: P
          basis: b
          !binary "Y2F0ZWdvcnk=": S
    YAML
    assert_load_fails_closed_on_yaml(yaml)
  end

  test "load fails closed on duplicate category keys inside one YAML entry for 1001" do
    yaml = <<~YAML
      files:
        "1001":
          name: SYNTH
          category: P
          basis: Synthetic.
          category: S
    YAML
    assert_load_fails_closed_on_yaml(yaml)
  end

  test "load fails closed on a YAML anchor reused for file 1001" do
    yaml = <<~YAML
      files:
        entry: &a
          name: SYNTH
          category: P
          basis: Synthetic.
        "1001": *a
    YAML
    assert_load_fails_closed_on_yaml(yaml)
  end

  test "load fails closed when the YAML root is a scalar" do
    assert_load_fails_closed_on_yaml("hello\n")
  end

  test "load fails closed when the YAML root is a list" do
    assert_load_fails_closed_on_yaml("- 1\n")
  end

  test "load fails closed when the YAML root is a mapping without files" do
    assert_load_fails_closed_on_yaml("version: 1\n")
  end

  test "load fails closed when the YAML file contains more than one document" do
    yaml = <<~YAML
      files:
        "1001":
          name: SYNTH
          category: P
          basis: Synthetic first document.
      ---
      files:
        "1002":
          name: SYNTH_OTHER
          category: I
          basis: Synthetic second document.
    YAML
    path = write_piks_yaml(yaml)
    piks = assert_nothing_raised { Corvid::Piks.load(path) }
    refute_empty piks.errors
    assert(
      piks.errors.any? { |msg| msg.match?(/more than one document/i) },
      "expected an error about multiple documents: #{piks.errors.inspect}"
    )
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(1001) }
  end

  test "load does not raise when the path is a directory" do
    piks = assert_nothing_raised { Corvid::Piks.load(Dir.tmpdir) }
    refute_empty piks.errors
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(1001) }
  end

  test "verify_access fails closed when operation names are not strings or symbols" do
    piks = synthetic_piks
    [ 0, false, [] ].each do |operation|
      errors = piks.verify_access(operation => [ 1001 ])
      refute_empty errors, "expected errors for operation #{operation.inspect}"
      assert(
        errors.all? { |msg| msg.match?(/could not be determined/i) },
        "expected could-not-be-determined messages for operation #{operation.inspect}"
      )
    end
  end

  test "verify_access does not raise for a UTF-16LE-encoded Symbol operation name" do
    piks = synthetic_piks
    operation = "op".encode("UTF-16LE").to_sym
    errors = assert_nothing_raised { piks.verify_access(operation => [ 1001 ]) }
    refute_empty errors
  end

  test "errors name the file key for an entry with an invalid UTF-8 name" do
    invalid_name = "\xff".dup.force_encoding("UTF-8")
    piks = assert_nothing_raised do
      Corvid::Piks.new(
        "7001" => { "name" => invalid_name, "category" => "P", "basis" => "Synthetic basis." }
      )
    end
    refute_empty piks.errors
    assert(
      piks.errors.any? { |msg| msg.include?("7001") },
      "expected an error naming file key 7001: #{piks.errors.inspect}"
    )
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category("7001") }
  end

  test "errors report nbsp-only name or basis as blank" do
    nbsp = "\u00A0"
    basis = "Synthetic unit-test basis."
    blank_name = Corvid::Piks.new("7002" => { "name" => nbsp, "category" => "P", "basis" => basis })
    assert(
      blank_name.errors.any? { |msg| msg.match?(/blank name/i) },
      "expected blank name error: #{blank_name.errors.inspect}"
    )

    blank_basis = Corvid::Piks.new("7003" => { "name" => "SYNTH", "category" => "P", "basis" => nbsp })
    assert(
      blank_basis.errors.any? { |msg| msg.match?(/blank basis/i) },
      "expected blank basis error: #{blank_basis.errors.inspect}"
    )
  end

  test "errors report a Hash entry with a default proc and do not classify it" do
    entry = Hash.new("P")
    piks = Corvid::Piks.new("7004" => entry)
    refute_empty piks.errors
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category("7004") }
  end

  test "shipped classification table file keys are exactly the pinned set" do
    files = YAML.load_file(Corvid::Piks::CLASSIFICATION_PATH).fetch("files")
    expected = %w[2 4 19 80 81 200 8994 9000001]
    assert_equal expected.sort, files.keys.sort
  end

  # -- shipped default table ----------------------------------------------------

  test "default classification table has no structural errors" do
    assert_equal [], Corvid::Piks.default.errors
  end

  test "default classification table is non-empty with basis on every entry" do
    yaml = YAML.load_file(Corvid::Piks::CLASSIFICATION_PATH)
    files = yaml.fetch("files")
    refute_empty files
    files.each_value do |entry|
      refute entry["basis"].to_s.strip.empty?, "expected non-blank basis for every shipped file entry"
    end
  end

  test "default memoises the same instance" do
    assert_same Corvid::Piks.default, Corvid::Piks.default
  end

  test "shipped classification table content is pinned for representative files" do
    piks = Corvid::Piks.default
    {
      2 => "P",
      9_000_001 => "P",
      200 => "I",
      4 => "I",
      80 => "K",
      81 => "K",
      19 => "S",
      8994 => "S"
    }.each do |file, expected_category|
      assert_equal expected_category, piks.category(file),
                   "expected file #{file} to classify as #{expected_category}"
    end
    assert piks.review_boundary?(19, 2)
    assert piks.review_boundary?(80, 2)
    refute piks.review_boundary?(2, 4)
  end

  # -- adapter fileman_file_access ----------------------------------------------

  test "Base MockAdapter and FhirAdapter fileman_file_access default to nil" do
    assert_nil Corvid::Adapters::Base.fileman_file_access
    assert_nil Corvid::Adapters::MockAdapter.fileman_file_access
    assert_nil Corvid::Adapters::FhirAdapter.fileman_file_access
  end

  test "verify_access on undeclared adapter access fails closed" do
    errors = Corvid::Piks.default.verify_access(Corvid::Adapters::Base.fileman_file_access)
    refute_empty errors
    assert(errors.all? { |msg| msg.match?(/could not be determined/i) })
  end

  test "every in-repo adapter with declared fileman_file_access passes PIKS verification" do
    load_in_repo_adapters!

    visited = []
    Corvid::Adapters.constants.sort.each do |name|
      const = Corvid::Adapters.const_get(name)
      next unless const.is_a?(Class) && const < Corvid::Adapters::Base

      visited << const

      access = const.fileman_file_access
      next if access.nil?

      errors = Corvid::Piks.default.verify_access(access)
      assert_equal [], errors,
                   "#{const} declares FileMan access but PIKS verification failed: #{errors.inspect}"
    end

    assert_includes visited, Corvid::Adapters::MockAdapter
    assert_includes visited, Corvid::Adapters::FhirAdapter
  end

  test "synthetic adapter subclass with an unclassified file fails PIKS verification" do
    stub = Class.new(Corvid::Adapters::Base) do
      def self.fileman_file_access
        { synthetic_operation: [ UNCLASSIFIED_FILE ] }
      end
    end

    errors = Corvid::Piks.default.verify_access(stub.fileman_file_access)
    refute_empty errors
    assert(errors.any? { |msg| msg.include?("synthetic_operation") && msg.include?(UNCLASSIFIED_FILE.to_s) })
  end

  private

  def assert_load_fails_closed_on_yaml(yaml)
    path = write_piks_yaml(yaml)
    piks = assert_nothing_raised { Corvid::Piks.load(path) }
    refute_empty piks.errors
    assert_raises(Corvid::Piks::UnclassifiedFileError) { piks.category(1001) }
  end

  def write_piks_yaml(body)
    file = Tempfile.new([ "corvid-piks", ".yml" ])
    file.write(body)
    file.flush
    path = file.path
    file.close
    path
  end

  def load_in_repo_adapters!
    Dir[ADAPTER_GLOB].sort.each { |path| require path }
  end
end
