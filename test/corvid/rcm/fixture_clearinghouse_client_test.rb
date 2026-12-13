# frozen_string_literal: true

require "minitest/autorun"
require "tempfile"
require "tmpdir"
require "yaml"
require "corvid"
require "corvid/rcm"
require_relative "claim_factory"

class Corvid::Rcm::FixtureClearinghouseClientTest < Minitest::Test
  Factory = Corvid::Rcm::ClaimFactory
  FIXED_CLOCK = -> { Time.utc(2026, 9, 1, 12, 0, 0) }

  def setup
    @client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: FIXED_CLOCK)
  end

  # -- the interface ---------------------------------------------------------

  def test_it_implements_the_clearinghouse_client_interface
    assert_kind_of Corvid::Rcm::ClearinghouseClient, @client
  end

  def test_the_interface_itself_refuses_to_pretend_it_works
    bare = Corvid::Rcm::ClearinghouseClient.new

    assert_raises(NotImplementedError) { bare.submit_claim(Factory.claim) }
    assert_raises(NotImplementedError) { bare.fetch_remittances }
    assert_raises(NotImplementedError) { bare.validate_claim(Factory.claim) }
  end

  # -- submission ------------------------------------------------------------

  def test_a_clean_claim_is_acknowledged_as_accepted
    ack = @client.submit_claim(Factory.claim)

    assert ack.accepted?
    refute ack.rejected?
    assert_equal "CLM-2001", ack.claim_identifier
    assert_equal "ACK-CLM-2001", ack.trace_number
    assert_equal :awaiting_adjudication, ack.disposition
    assert_empty ack.edits
  end

  def test_an_acceptance_is_not_a_payment_decision
    ack = @client.submit_claim(Factory.claim)

    refute_respond_to ack, :denied?, "an acknowledgment must never answer a denial question"
    assert_nil ack.work_queue
  end

  def test_submission_is_deterministic
    first = @client.submit_claim(Factory.claim)
    second = Corvid::Rcm::FixtureClearinghouseClient.new(clock: FIXED_CLOCK).submit_claim(Factory.claim)

    assert_equal first, second
  end

  def test_submitted_claims_are_recorded_in_order
    @client.submit_claim(Factory.claim(identifier: "CLM-A"))
    @client.submit_claim(Factory.claim(identifier: "CLM-B"))

    assert_equal %w[CLM-A CLM-B], @client.submitted.map(&:identifier)
  end

  # -- rejection (never adjudicated, never a denial) -------------------------

  def test_a_canned_277ca_rejection_routes_to_rework_not_appeal
    ack = @client.submit_claim(Factory.claim(identifier: "CLM-RJ-0001"))

    assert ack.rejected?
    assert_equal "277CA", ack.transaction_set
    assert_equal :fix_and_resubmit, ack.disposition
    assert_equal :claim_rework, ack.work_queue
    assert_match(/billing provider NPI is not on file/, ack.reasons.first)
  end

  def test_a_999_syntax_rejection_is_still_a_rejection
    ack = @client.submit_claim(Factory.claim(identifier: "CLM-RJ-0002"))

    assert ack.rejected?
    assert_equal "999", ack.transaction_set
    assert_equal :fix_and_resubmit, ack.disposition
  end

  def test_a_rejection_can_carry_several_edits
    ack = @client.submit_claim(Factory.claim(identifier: "CLM-RJ-0003"))

    assert_equal 2, ack.edits.length
    assert_equal %w[A3:21 A3:249], ack.edits.map(&:code)
  end

  def test_a_claim_with_no_billing_provider_npi_is_rejected_at_the_front_door
    ack = @client.submit_claim(Factory.claim(billing_provider_npi: nil))

    assert ack.rejected?
    assert_match(/billing provider NPI is missing/, ack.reasons.first)
  end

  def test_unicode_whitespace_billing_provider_npi_fails_validation_with_missing_npi_edit
    missing = Corvid::Rcm::FixtureClearinghouseClient::MISSING_BILLING_NPI_EDIT

    result = @client.validate_claim(Factory.claim(billing_provider_npi: "\u00A0"))

    refute result.valid?
    assert_equal [ missing ], result.edits
    assert_empty @client.submitted
  end

  def test_an_unknown_outcome_cannot_be_constructed
    assert_raises(ArgumentError) do
      Corvid::Rcm::Acknowledgment.new(claim_identifier: "X", trace_number: "Y", outcome: :denied)
    end
  end

  # -- validation (pre-submission; never records submitted) ------------------

  def test_a_clean_claim_validates_without_edits
    result = @client.validate_claim(Factory.claim)

    assert result.valid?
    assert_empty result.edits
    assert_equal "CLM-2001", result.claim_identifier
    assert_nil result.raw_reference
    assert_empty @client.submitted
  end

  def test_a_claim_with_no_billing_provider_npi_fails_validation_with_the_missing_npi_edit
    missing = Corvid::Rcm::FixtureClearinghouseClient::MISSING_BILLING_NPI_EDIT

    [ nil, "  " ].each do |bad_npi|
      result = @client.validate_claim(Factory.claim(billing_provider_npi: bad_npi))

      refute result.valid?
      assert_equal [ missing ], result.edits
      assert_empty @client.submitted
    end
  end

  def test_canned_rejection_claims_fail_validation_with_the_table_edits
    expectations = {
      "CLM-RJ-0001" => [
        edit("A7:562",
             "Entity's National Provider Identifier (NPI) — the billing provider NPI is not on file with this payer.",
             "NM1*85 billing provider", "claim")
      ],
      "CLM-RJ-0002" => [
        edit("IK403:I12",
             "Implementation pattern match failure — the subscriber member identifier is not in a format this payer accepts.",
             "NM1*IL*09 subscriber member id", "segment")
      ],
      "CLM-RJ-0003" => [
        edit("A3:21",
             "Missing or invalid information — the diagnosis code pointed to by the service line is not a billable code.",
             "HI*ABK diagnosis", "claim"),
        edit("A3:249",
             "Missing or invalid information — the place of service code conflicts with the submitted modifier.",
             "SV105 place of service", "line")
      ]
    }

    expectations.each do |claim_id, expected_edits|
      result = @client.validate_claim(Factory.claim(identifier: claim_id))

      refute result.valid?
      assert_equal expected_edits, result.edits
      assert_equal claim_id, result.claim_identifier
      assert_nil result.raw_reference
    end
  end

  def test_validation_edits_match_submit_rejection_edits_for_the_same_claim
    claim = Factory.claim(identifier: "CLM-RJ-0003")
    submit_client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: FIXED_CLOCK)

    submit_ack = submit_client.submit_claim(claim)
    validation = @client.validate_claim(claim)

    assert submit_ack.rejected?
    refute validation.valid?
    assert_equal submit_ack.edits, validation.edits
    refute_empty submit_client.submitted
    assert_empty @client.submitted
  end

  def test_validating_never_appends_to_submitted_even_when_called_repeatedly
    claim = Factory.claim
    bad = Factory.claim(billing_provider_npi: nil)

    3.times { @client.validate_claim(claim) }
    2.times { @client.validate_claim(bad) }

    assert_empty @client.submitted
  end

  def test_validate_then_submit_records_the_claim_once
    claim = Factory.claim

    @client.validate_claim(claim)
    @client.validate_claim(claim)
    @client.submit_claim(claim)

    assert_equal [ claim ], @client.submitted
  end

  def test_validate_claim_rejects_nil_and_non_claim_arguments
    assert_raises(ArgumentError) { @client.validate_claim(nil) }
    assert_raises(ArgumentError) { @client.validate_claim("not a claim") }
  end

  def test_validate_claim_fails_closed_when_canned_edit_source_is_broken
    table = Tempfile.new([ "broken_ack_table", ".yml" ])
    table.write(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        "CLM-RJ-0001":
          transaction_set: "#{PLANTED_TABLE_TEXT}"
          edits:
            - code: "A7:562"
              element: "NM1*85 billing provider"
              level: claim
    YAML
    table.close

    client = Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: table.path,
      clock: FIXED_CLOCK
    )
    claim = Factory.claim(identifier: "CLM-RJ-0001")

    # Validation that cannot be completed answers "not valid" with a named
    # reason: never "valid", never an exception.
    assert_validation_incomplete(client.validate_claim(claim), claim, client)
    assert_empty client.submitted

    # Submission is unchanged: a missing `description` key still raises.
    submit_client = Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: table.path,
      clock: FIXED_CLOCK
    )
    submit_error = assert_raises(KeyError) { submit_client.submit_claim(claim) }

    refute_instance_of Corvid::Rcm::ClaimValidation, submit_error
    assert_empty submit_client.submitted
  ensure
    table&.unlink
  end

  def test_listed_rejection_with_transaction_set_only_and_no_edits_is_broken_canned_source
    assert_broken_clm_rj_0001_rejection_table_fails_closed(<<~YAML)
        transaction_set: "999"
    YAML
  end

  def test_listed_rejection_with_empty_edits_array_is_broken_canned_source
    assert_broken_clm_rj_0001_rejection_table_fails_closed(<<~YAML)
        transaction_set: "277CA"
        edits: []
    YAML
  end

  def test_listed_rejection_with_null_entry_is_broken_canned_source
    assert_broken_clm_rj_0001_rejection_table_fails_closed("")
  end

  def test_listed_rejection_with_blank_edit_description_is_broken_canned_source
    assert_broken_clm_rj_0001_rejection_table_fails_closed(<<~YAML)
        edits:
          - code: "A7:562"
            description: ""
            element: "NM1*85 billing provider"
            level: claim
    YAML
  end

  def test_listed_rejection_with_blank_edit_code_is_broken_canned_source
    assert_broken_clm_rj_0001_rejection_table_fails_closed(<<~YAML)
        edits:
          - code: "   "
            description: "Entity's National Provider Identifier (NPI) — the billing provider NPI is not on file with this payer."
            element: "NM1*85 billing provider"
            level: claim
    YAML
  end

  # -- rejection keys are quoted strings (#738 round 5) ------------------------
  #
  # A `rejections:` key names a claim by the string a single- or double-quoted
  # scalar denotes. An unquoted key, however ordinary it looks, is refused when
  # the client is built: nothing is paired by position and nothing is re-read
  # from the text YAML would have typed into a number, a boolean or nil.

  def test_unquoted_integer_rejection_key_refuses_construction
    assert_ambiguous_table_refuses_construction(literal_key_table_yaml("2001"), key_texts: [ "2001" ])
  end

  def test_rejection_table_quoted_integer_key_matches_string_claim_identifier
    table = Tempfile.new([ "integer_key_ack_table", ".yml" ])
    table.write(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        "2001":
          transaction_set: "277CA"
          edits:
            - code: "SYN:2001"
              description: "Synthetic canned rejection for a numeric YAML rejection key."
              element: "NM1*85 billing provider"
              level: claim
    YAML
    table.close

    claim = Factory.claim(identifier: "2001")
    expected_edit = edit(
      "SYN:2001",
      "Synthetic canned rejection for a numeric YAML rejection key.",
      "NM1*85 billing provider",
      "claim"
    )

    validate_client = Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: table.path,
      clock: FIXED_CLOCK
    )
    validation = validate_client.validate_claim(claim)

    refute validation.valid?
    assert_equal [ expected_edit ], validation.edits
    assert_equal "2001", validation.claim_identifier
    assert_empty validate_client.submitted

    submit_client = Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: table.path,
      clock: FIXED_CLOCK
    )
    ack = submit_client.submit_claim(claim)

    assert ack.rejected?
    assert_equal [ expected_edit ], ack.edits
    assert_equal "2001", ack.claim_identifier
  ensure
    table&.unlink
  end

  # Each key below, written unquoted, is what the comment says Psych would
  # turn it into, so unquoted it is refused. Quoted, it is the string itself.
  LITERAL_TEXT_REJECTION_KEYS = [
    "0012345", # octal integer 5349
    "12_345",  # integer 12345
    "0x1F",    # hexadecimal integer 31
    "1.50",    # float 1.5
    "NO"       # boolean false
  ].freeze
  LITERAL_KEY_EDIT_DESCRIPTION = "Synthetic canned rejection for a literal-text YAML rejection key."

  LITERAL_TEXT_REJECTION_KEYS.each do |key|
    define_method("test_unquoted_rejection_key_#{key}_refuses_construction") do
      # `NO` is too short a text to look for in a message; the others are not.
      texts = key == "NO" ? [] : [ key ]

      assert_ambiguous_table_refuses_construction(literal_key_table_yaml(key), key_texts: texts)
    end

    define_method("test_quoted_rejection_key_#{key}_matches_claim_identifier_by_literal_text") do
      with_literal_key_rejection_table(%("#{key}")) do |path|
        claim = Factory.claim(identifier: key)

        validate_client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
        validation = validate_client.validate_claim(claim)

        refute validation.valid?, "claim #{key.inspect} is listed under the quoted key #{key}; it must not validate clean"
        assert_equal [ literal_key_edit ], validation.edits
        assert_equal key, validation.claim_identifier
        assert_empty validate_client.submitted

        submit_client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
        ack = submit_client.submit_claim(claim)

        assert ack.rejected?, "claim #{key.inspect} is listed under the quoted key #{key}; it must not be accepted"
        assert_equal [ literal_key_edit ], ack.edits
        assert_equal key, ack.claim_identifier
      end
    end
  end

  def test_quoted_octal_looking_rejection_key_does_not_match_its_yaml_integer_value
    assert_claim_clean_against_literal_key_table('"0012345"', "5349")
  end

  def test_quoted_decimal_rejection_key_does_not_match_its_yaml_float_value
    assert_claim_clean_against_literal_key_table('"1.50"', "1.5")
  end

  def test_quoted_underscore_rejection_key_does_not_match_its_yaml_integer_value
    assert_claim_clean_against_literal_key_table('"12_345"', "12345")
  end

  def test_quoted_hexadecimal_rejection_key_does_not_match_its_yaml_integer_value
    assert_claim_clean_against_literal_key_table('"0x1F"', "31")
  end

  def test_quoted_boolean_looking_rejection_key_does_not_match_its_yaml_boolean_value
    assert_claim_clean_against_literal_key_table('"NO"', "false")
  end

  def test_single_quoted_integer_rejection_key_matches_only_that_identifier
    with_literal_key_rejection_table("'2001'") do |path|
      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)

      listed = client.validate_claim(Factory.claim(identifier: "2001"))

      refute listed.valid?
      assert_equal [ literal_key_edit ], listed.edits
      assert_equal "2001", listed.claim_identifier

      other = client.validate_claim(Factory.claim(identifier: "CLM-2001"))

      assert other.valid?
      assert_empty other.edits
      assert_empty client.submitted
    end
  end

  # A double-quoted key is the string it denotes, escapes resolved.
  def test_double_quoted_escape_in_a_rejection_key_matches_the_string_it_denotes
    with_literal_key_rejection_table('"CLM\x2DSYN-0001"') do |path|
      assert_includes File.read(path), 'CLM\x2DSYN-0001', "the table must hold the escape, not the hyphen"

      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
      claim = Factory.claim(identifier: "CLM-SYN-0001")
      validation = client.validate_claim(claim)

      refute validation.valid?
      assert_equal [ literal_key_edit ], validation.edits
      assert_equal "CLM-SYN-0001", validation.claim_identifier
      assert_empty client.submitted

      ack = client.submit_claim(claim)

      assert ack.rejected?
      assert_equal [ literal_key_edit ], ack.edits

      spelled = client.validate_claim(Factory.claim(identifier: 'CLM\x2DSYN-0001'))

      assert spelled.valid?, "the escape text itself is not the identifier the key denotes"
    end
  end

  def test_unquoted_tilde_rejection_key_refuses_construction
    assert_ambiguous_table_refuses_construction(literal_key_table_yaml("~"), key_texts: [])
  end

  def test_quoted_tilde_rejection_key_matches_only_the_literal_tilde_identifier
    with_literal_key_rejection_table('"~"') do |path|
      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)

      tilde = client.validate_claim(Factory.claim(identifier: "~"))

      refute tilde.valid?, "the key is the quoted text ~, so claim \"~\" is listed"
      assert_equal [ literal_key_edit ], tilde.edits
      assert_equal "~", tilde.claim_identifier

      other = client.validate_claim(Factory.claim(identifier: "CLM-2001"))

      assert other.valid?
      assert_empty other.edits
      assert_empty client.submitted

      ack = client.submit_claim(Factory.claim(identifier: "~"))

      assert ack.rejected?
      assert_equal [ literal_key_edit ], ack.edits
    end
  end

  # A validation that cannot name its claim cannot be routed. Raising is the
  # fail-closed answer; "valid" never is.
  def test_validate_claim_raises_for_a_claim_with_a_nil_or_blank_identifier
    [ nil, "", "   " ].each do |identifier|
      result = nil

      assert_raises(ArgumentError, "identifier #{identifier.inspect}") do
        result = @client.validate_claim(Factory.claim(identifier: identifier))
      end
      assert_nil result, "no ClaimValidation may be returned for identifier #{identifier.inspect}"
    end
    assert_empty @client.submitted
  end

  def test_validate_claim_raises_for_a_blank_identifier_even_when_the_table_has_a_tilde_key
    with_literal_key_rejection_table('"~"') do |path|
      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)

      [ nil, "", "   " ].each do |identifier|
        result = nil

        assert_raises(ArgumentError, "identifier #{identifier.inspect}") do
          result = client.validate_claim(Factory.claim(identifier: identifier))
        end
        assert_nil result, "no ClaimValidation may be returned for identifier #{identifier.inspect}"
      end
      assert_empty client.submitted
    end
  end

  # -- tables that fail to load (#738 round 5) ---------------------------------
  #
  # A table whose rejections cannot be read as "quoted string key => entry"
  # builds no client: ArgumentError, with a fixed message that repeats no key
  # text, and never a Psych exception class. Claim keys below are quoted unless
  # the unquoted key is the case, so each table is refused for its own reason.

  SYN_KEY = "CLM-SYN-0001"
  SYN_KEY_B = "CLM-SYN-0002"
  SYN_ENTRY = %({edits: [{code: "SYN:KEY", description: "#{LITERAL_KEY_EDIT_DESCRIPTION}"}]}).freeze
  TABLE_HEAD = %(default_transaction_set: "277CA"\n)
  BINARY_SYN_KEY = [ SYN_KEY ].pack("m0").freeze

  REFUSED_TABLES = {
    # The document root is not an untagged mapping.
    "the_root_is_a_sequence" => %(- "#{SYN_KEY}": #{SYN_ENTRY}\n),
    "the_root_is_a_scalar" => %("#{SYN_KEY}"\n),
    "the_file_is_empty" => "",
    "the_file_holds_only_a_comment" => "# no table here\n",
    "the_root_mapping_is_tagged_hash_with_ivars" =>
      %(--- !ruby/hash-with-ivars\n"elements":\n  "rejections":\n    "#{SYN_KEY}": #{SYN_ENTRY}\n"ivars": {}\n),
    "the_root_mapping_is_tagged_map" => %(--- !!map\n#{TABLE_HEAD}rejections:\n  "#{SYN_KEY}": #{SYN_ENTRY}\n),

    # `rejections` is present but is not an untagged mapping.
    "rejections_is_a_sequence" => %(#{TABLE_HEAD}rejections: []\n),
    "rejections_is_a_sequence_of_entries" => %(#{TABLE_HEAD}rejections:\n  - "#{SYN_KEY}": #{SYN_ENTRY}\n),
    "rejections_is_a_string" => %(#{TABLE_HEAD}rejections: "x"\n),
    "rejections_is_a_tilde" => %(#{TABLE_HEAD}rejections: ~\n),
    "rejections_has_no_value" => %(#{TABLE_HEAD}rejections:\n),
    "rejections_is_tagged_hash_with_ivars_with_quoted_keys" =>
      %(#{TABLE_HEAD}rejections: !ruby/hash-with-ivars\n  "elements":\n    "#{SYN_KEY}": #{SYN_ENTRY}\n  "ivars": {}\n),
    "rejections_is_tagged_map" => %(#{TABLE_HEAD}rejections: !!map\n  "#{SYN_KEY}": #{SYN_ENTRY}\n),
    "rejections_is_tagged_ruby_hash" => %(#{TABLE_HEAD}rejections: !ruby/hash:Hash\n  "#{SYN_KEY}": #{SYN_ENTRY}\n),

    # A key under `rejections` is not a single- or double-quoted scalar.
    "a_rejection_key_is_a_plain_scalar" => %(#{TABLE_HEAD}rejections:\n  #{SYN_KEY}: #{SYN_ENTRY}\n),
    "one_rejection_key_of_two_is_a_plain_scalar" =>
      %(#{TABLE_HEAD}rejections:\n  "#{SYN_KEY}": #{SYN_ENTRY}\n  #{SYN_KEY_B}: #{SYN_ENTRY}\n),
    "a_rejection_key_is_a_literal_block_scalar" =>
      %(#{TABLE_HEAD}rejections:\n  ? |-\n    #{SYN_KEY}\n  : #{SYN_ENTRY}\n),
    "a_rejection_key_is_a_folded_block_scalar" =>
      %(#{TABLE_HEAD}rejections:\n  ? >-\n    #{SYN_KEY}\n  : #{SYN_ENTRY}\n),
    "a_rejection_key_is_a_sequence" => %(#{TABLE_HEAD}rejections:\n  ["#{SYN_KEY}"]: #{SYN_ENTRY}\n),
    "a_rejection_key_is_a_mapping" => %(#{TABLE_HEAD}rejections:\n  {"#{SYN_KEY}": "x"}: #{SYN_ENTRY}\n),
    "a_rejection_key_is_an_alias" =>
      %(default_transaction_set: &key "#{SYN_KEY}"\nrejections:\n  *key : #{SYN_ENTRY}\n),
    "a_rejection_key_is_a_plain_merge_key" =>
      %(#{TABLE_HEAD}rejections:\n  <<: {"#{SYN_KEY}": #{SYN_ENTRY}}\n),
    "a_rejection_key_is_a_single_quoted_merge_key" =>
      %(#{TABLE_HEAD}rejections:\n  '<<': {"#{SYN_KEY}": #{SYN_ENTRY}}\n),
    "a_rejection_key_is_a_double_quoted_merge_key" =>
      %(#{TABLE_HEAD}rejections:\n  "<<": {"#{SYN_KEY}": #{SYN_ENTRY}}\n),
    "a_rejection_key_is_a_quoted_merge_key_with_a_usable_entry" =>
      %(#{TABLE_HEAD}rejections:\n  "<<": #{SYN_ENTRY}\n),

    # A key under `rejections` carries a tag, even when quoted.
    "a_quoted_rejection_key_is_tagged_str" => %(#{TABLE_HEAD}rejections:\n  !!str "#{SYN_KEY}": #{SYN_ENTRY}\n),
    "a_quoted_rejection_key_is_tagged_binary" =>
      %(#{TABLE_HEAD}rejections:\n  !!binary "#{BINARY_SYN_KEY}": #{SYN_ENTRY}\n),
    "a_quoted_rejection_key_has_a_local_tag" => %(#{TABLE_HEAD}rejections:\n  !claim "#{SYN_KEY}": #{SYN_ENTRY}\n),

    # Two keys under `rejections` denote the same string.
    "double_and_single_quoted_keys_denote_the_same_string" =>
      %(#{TABLE_HEAD}rejections:\n  "#{SYN_KEY}": #{SYN_ENTRY}\n  '#{SYN_KEY}': #{SYN_ENTRY}\n),
    "an_escaped_key_and_a_plain_spelled_key_denote_the_same_string" =>
      %(#{TABLE_HEAD}rejections:\n  "CLM\\x2DSYN-0001": #{SYN_ENTRY}\n  "#{SYN_KEY}": #{SYN_ENTRY}\n),
    "the_same_double_quoted_key_is_written_twice" =>
      %(#{TABLE_HEAD}rejections:\n  "#{SYN_KEY}": #{SYN_ENTRY}\n  "#{SYN_KEY}": #{SYN_ENTRY}\n),

    # Aliases anywhere in the table (the safe loader runs with aliases off).
    "an_entry_is_an_alias_of_another_entry" =>
      %(#{TABLE_HEAD}rejections:\n  "#{SYN_KEY}": &entry #{SYN_ENTRY}\n  "#{SYN_KEY_B}": *entry\n),
    "an_entry_value_is_an_alias_of_a_root_value" =>
      %(default_transaction_set: &set "277CA"\nrejections:\n  "#{SYN_KEY}":\n    transaction_set: *set\n) +
      %(    edits: [{code: "SYN:KEY", description: "#{LITERAL_KEY_EDIT_DESCRIPTION}"}]\n),
    "an_alias_outside_rejections" =>
      %(default_transaction_set: &set "277CA"\ndefault_outcome: *set\nrejections:\n  "#{SYN_KEY}": #{SYN_ENTRY}\n),

    # Object tags anywhere in the table, and values the safe loader refuses.
    "a_ruby_object_tag_on_a_root_value" =>
      %(#{TABLE_HEAD}default_outcome: !ruby/object:Object {}\nrejections:\n  "#{SYN_KEY}": #{SYN_ENTRY}\n),
    "a_ruby_object_tag_on_an_entry" =>
      %(#{TABLE_HEAD}rejections:\n  "#{SYN_KEY}": !ruby/object:Object #{SYN_ENTRY}\n),
    "a_ruby_object_tag_inside_an_edit" =>
      %(#{TABLE_HEAD}rejections:\n  "#{SYN_KEY}": {edits: [{code: "SYN:KEY", description: !ruby/object:Object {}}]}\n),
    "a_ruby_object_tag_on_a_claim_that_is_never_looked_up" =>
      %(#{TABLE_HEAD}rejections:\n  "#{SYN_KEY}": #{SYN_ENTRY}\n  "#{SYN_KEY_B}": !ruby/object:Object {}\n),
    "a_symbol_value_the_safe_loader_refuses" =>
      %(#{TABLE_HEAD}rejections:\n  "#{SYN_KEY}":\n    edits:\n) +
      %(      - code: "SYN:KEY"\n        description: "synthetic"\n        level: :claim\n),

    # A table that is not YAML at all.
    "the_table_has_a_syntax_error" => %(#{TABLE_HEAD}rejections:\n  "#{SYN_KEY}": {edits: [\n)
  }.freeze

  REFUSED_TABLES.each do |name, yaml|
    define_method("test_construction_refuses_a_table_where_#{name}") do
      assert_ambiguous_table_refuses_construction(
        yaml,
        key_texts: [ SYN_KEY, SYN_KEY_B, BINARY_SYN_KEY, 'CLM\x2DSYN-0001' ]
      )
    end
  end

  # The table reported against the head (H1): tagged `rejections` made
  # positional pairing hand `CLM-1` a clean answer and claim `elements`
  # CLM-1's edits. It must not load, and the message names neither.
  def test_a_hash_with_ivars_tagged_rejections_mapping_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML, key_texts: %w[CLM-1 CLM-2 elements])
      default_transaction_set: "277CA"
      rejections: !ruby/hash-with-ivars
        elements:
          CLM-1: {edits: [{code: "A3:21", description: "synthetic"}]}
          CLM-2: {edits: [{code: "A3:99", description: "synthetic"}]}
        ivars: {}
    YAML
  end

  # No Psych exception class may escape construction, whatever the table.
  def test_construction_never_raises_a_psych_exception_class
    REFUSED_TABLES.each do |name, yaml|
      table = Tempfile.new([ "refused_ack_table", ".yml" ])
      table.write(yaml)
      table.close

      begin
        Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: table.path, clock: FIXED_CLOCK)
      rescue Psych::Exception => e
        flunk "#{name}: construction raised #{e.class}, a Psych exception class"
      rescue ArgumentError
        nil
      ensure
        table.unlink
      end
    end
  end

  # `rejections: {}` lists no claim. That is a determination, like a table
  # with no `rejections` key: the front-door rule still applies.
  def test_an_empty_rejections_mapping_constructs_and_lists_no_claim
    table = Tempfile.new([ "empty_rejections_ack_table", ".yml" ])
    table.write(%(default_transaction_set: "277CA"\nrejections: {}\n))
    table.close

    client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: table.path, clock: FIXED_CLOCK)
    result = client.validate_claim(Factory.claim(identifier: "CLM-2001"))

    assert result.valid?
    assert_empty result.edits
    refute result.incomplete?
    assert_empty client.submitted

    missing = client.validate_claim(Factory.claim(identifier: "CLM-2001", billing_provider_npi: nil))

    refute missing.valid?
    assert_equal [ Corvid::Rcm::FixtureClearinghouseClient::MISSING_BILLING_NPI_EDIT ], missing.edits
  ensure
    table&.unlink
  end

  # -- the shipped table --------------------------------------------------------

  def test_the_shipped_table_quotes_every_rejection_key
    root = Psych.parse_file(Corvid::Rcm::FixtureClearinghouseClient::ACKNOWLEDGMENT_TABLE).root

    assert_instance_of Psych::Nodes::Mapping, root
    assert_nil root.tag
    pairs = root.children.each_slice(2).select do |key, _|
      key.is_a?(Psych::Nodes::Scalar) && key.value == "rejections"
    end

    assert_equal 1, pairs.length
    rejections = pairs.first.last

    assert_instance_of Psych::Nodes::Mapping, rejections
    assert_nil rejections.tag
    keys = rejections.children.each_slice(2).map(&:first)
    quoted_styles = [ Psych::Nodes::Scalar::SINGLE_QUOTED, Psych::Nodes::Scalar::DOUBLE_QUOTED ]

    keys.each do |key|
      assert_instance_of Psych::Nodes::Scalar, key
      assert_includes quoted_styles, key.style, "shipped rejection key #{key.value} must be quoted"
      assert_nil key.tag, "shipped rejection key #{key.value} must carry no tag"
      assert_nil key.anchor
    end
    assert_equal %w[CLM-RJ-0001 CLM-RJ-0002 CLM-RJ-0003], keys.map(&:value)
  end

  # -- submit_claim records nothing when the acknowledgment cannot be built ----

  def test_submit_claim_records_nothing_when_the_clock_raises_for_an_accepted_claim
    assert_submit_records_nothing_when_the_clock_raises(Factory.claim)
  end

  def test_submit_claim_records_nothing_when_the_clock_raises_for_a_rejected_claim
    assert_submit_records_nothing_when_the_clock_raises(Factory.claim(identifier: "CLM-RJ-0001"))
  end

  # -- an incomplete validation goes to rework, never out and never a denial ---

  def test_an_incomplete_validation_routes_to_claim_rework_and_is_never_submitted_or_a_denial
    table = Tempfile.new([ "incomplete_ack_table", ".yml" ])
    table.write(%(default_transaction_set: "277CA"\nrejections:\n  "#{SYN_KEY}":\n    edits: []\n))
    table.close

    client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: table.path, clock: FIXED_CLOCK)
    claim = Factory.claim(identifier: SYN_KEY)
    validation = client.validate_claim(claim)

    refute validation.valid?
    assert validation.incomplete?
    assert_empty client.submitted
    assert_validation_incomplete(validation, claim, client)

    ack = validation.to_acknowledgment

    assert ack.rejected?
    refute ack.accepted?
    assert_equal :fix_and_resubmit, ack.disposition
    assert_equal :claim_rework, ack.work_queue
    assert_equal "validation", ack.transaction_set
    refute_respond_to ack, :denied?
    refute_respond_to validation, :denied?
    assert_empty client.submitted
  ensure
    table&.unlink
  end

  # -- a table that cannot be indexed unambiguously (#738 round 3) -------------
  #
  # Key texts are read from the parsed node tree and values from the loaded
  # table. Where YAML lets the two disagree (a merge key, a tagged key, a
  # repeated `rejections` key) a listed claim could validate clean or pick up
  # another claim's edits. No such client may exist: construction raises, and
  # the message names no key.

  def test_a_merge_key_mapping_inside_rejections_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        <<:
          "#{AMBIGUOUS_KEY_A}":
      #{ambiguous_entry(10)}
        "#{AMBIGUOUS_KEY_B}":
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_merge_key_sequence_inside_rejections_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        <<:
          - "#{AMBIGUOUS_KEY_A}":
      #{ambiguous_entry(14)}
        "#{AMBIGUOUS_KEY_B}":
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_quoted_merge_key_inside_rejections_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        "<<":
          "#{AMBIGUOUS_KEY_A}":
      #{ambiguous_entry(10)}
        "#{AMBIGUOUS_KEY_B}":
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_binary_tagged_rejection_key_refuses_construction
    encoded = [ AMBIGUOUS_KEY_A ].pack("m0")

    assert_ambiguous_table_refuses_construction(<<~YAML, key_texts: AMBIGUOUS_KEY_TEXTS + [ encoded ])
      default_transaction_set: "277CA"
      rejections:
        !!binary "#{encoded}":
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_str_tagged_rejection_key_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        !!str "#{AMBIGUOUS_KEY_A}":
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_duplicate_root_rejections_key_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        "#{AMBIGUOUS_KEY_A}":
      #{ambiguous_entry(8)}
      rejections:
        "#{AMBIGUOUS_KEY_B}":
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_root_level_merge_key_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        "#{AMBIGUOUS_KEY_B}":
      #{ambiguous_entry(8)}
      <<:
        rejections:
          "#{AMBIGUOUS_KEY_A}":
      #{ambiguous_entry(10)}
    YAML
  end

  # -- a root key spelled through a tag (#738 round 4) -------------------------
  #
  # A tagged root key can load as `rejections` while the node walk, which
  # compares scalar text, sees no `rejections` key and lists no claim: every
  # canned rejection under it would validate clean. Absence in the node walk
  # is not a determination when the loaded table disagrees. Any explicit tag
  # on a root key refuses construction, and so does a loaded `rejections` key
  # that the node walk cannot find as a plain key.

  def test_a_binary_tagged_root_rejections_key_refuses_construction
    encoded = [ "rejections" ].pack("m0")

    assert_equal "cmVqZWN0aW9ucw==", encoded
    assert_ambiguous_table_refuses_construction(<<~YAML, key_texts: AMBIGUOUS_KEY_TEXTS + [ encoded ])
      default_transaction_set: "277CA"
      !!binary #{encoded}:
        "#{AMBIGUOUS_KEY_A}":
      #{ambiguous_entry(4)}
    YAML
  end

  def test_a_binary_tagged_root_rejections_key_as_the_only_root_key_refuses_construction
    encoded = [ "rejections" ].pack("m0")

    assert_ambiguous_table_refuses_construction(<<~YAML, key_texts: AMBIGUOUS_KEY_TEXTS + [ encoded ])
      !!binary #{encoded}:
        "#{AMBIGUOUS_KEY_A}": {edits: [{code: "SYN:AMB", description: "Synthetic ambiguous-table edit."}]}
    YAML
  end

  def test_a_str_tagged_root_rejections_key_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      !!str rejections:
        "#{AMBIGUOUS_KEY_A}":
      #{ambiguous_entry(4)}
    YAML
  end

  def test_a_tagged_root_key_other_than_rejections_refuses_construction
    tagged = "default_transaction_set"

    assert_ambiguous_table_refuses_construction(<<~YAML, key_texts: AMBIGUOUS_KEY_TEXTS + [ tagged ])
      !!str #{tagged}: "277CA"
      rejections:
        "#{AMBIGUOUS_KEY_A}":
      #{ambiguous_entry(4)}
    YAML
  end

  # The premise of the round: the loaded table does have a `rejections` key
  # holding the claim, so "the node walk found none" cannot mean "none listed".
  def test_a_binary_tagged_root_key_safe_loads_as_a_rejections_key
    loaded = YAML.safe_load(<<~YAML)
      !!binary #{[ 'rejections' ].pack('m0')}:
        "#{AMBIGUOUS_KEY_A}": {edits: [{code: "SYN:AMB", description: "Synthetic ambiguous-table edit."}]}
    YAML

    assert loaded.key?("rejections")
    assert loaded.fetch("rejections").key?(AMBIGUOUS_KEY_A)
  end

  # A table with no `rejections` key lists no claim. That is a determination,
  # not a broken table: the front-door rule still applies.
  def test_a_table_with_no_rejections_key_constructs_and_lists_no_claim
    table = Tempfile.new([ "no_rejections_ack_table", ".yml" ])
    table.write(<<~YAML)
      default_transaction_set: "277CA"
    YAML
    table.close

    client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: table.path, clock: FIXED_CLOCK)
    claim = Factory.claim(identifier: "CLM-2001")

    refute_nil claim.billing_provider_npi
    result = client.validate_claim(claim)

    assert result.valid?
    assert_empty result.edits
    refute result.incomplete?
    assert_equal "CLM-2001", result.claim_identifier
    assert_empty client.submitted
  ensure
    table&.unlink
  end

  def test_claim_not_listed_in_rejections_table_with_billing_npi_validates_clean
    table = Tempfile.new([ "partial_ack_table", ".yml" ])
    table.write(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        "CLM-RJ-0002":
          transaction_set: "999"
          edits:
            - code: "IK403:I12"
              description: "Implementation pattern match failure — the subscriber member identifier is not in a format this payer accepts."
              element: "NM1*IL*09 subscriber member id"
              level: segment
    YAML
    table.close

    client = Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: table.path,
      clock: FIXED_CLOCK
    )
    result = client.validate_claim(Factory.claim(identifier: "CLM-2001"))

    assert result.valid?
    assert_empty result.edits
    assert_empty client.submitted
  ensure
    table&.unlink
  end

  def test_a_failed_validation_routes_like_a_rejected_277ca_not_a_denial
    validation = @client.validate_claim(Factory.claim(billing_provider_npi: nil))
    ack = validation.to_acknowledgment

    assert ack.rejected?
    assert_equal "validation", ack.transaction_set
    assert_equal :fix_and_resubmit, ack.disposition
    assert_equal :claim_rework, ack.work_queue
    refute_respond_to ack, :denied?
  end

  # -- one document, no tags, one fixed refusal (#738 round 6) -----------------
  #
  # The table is one YAML document. A second document is never read by a
  # loader that stops at the first, so a claim listed there would validate
  # clean; a stream with more than one document builds no client.

  ROUND6_KEY = "CLM-SYN-0001"
  ROUND6_EDIT_CODE = "A1:1"
  ROUND6_EDIT_DESCRIPTION = "synthetic edit"
  ROUND6_ENTRY = %({edits: [{code: "#{ROUND6_EDIT_CODE}", description: "#{ROUND6_EDIT_DESCRIPTION}"}]}).freeze
  ROUND6_LISTED = %(rejections: {"#{ROUND6_KEY}": #{ROUND6_ENTRY}}\n).freeze
  ROUND6_TABLE = %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": #{ROUND6_ENTRY}\n).freeze
  REFUSED_TABLE_MESSAGE = "rejection table cannot be read"
  ROUND6_ABSENT_TEXTS = [ ROUND6_KEY, ROUND6_EDIT_CODE, ROUND6_EDIT_DESCRIPTION, "277CA", "abc", "float", "ruby", "ivars" ].freeze
  UTF8_BOM = "\xEF\xBB\xBF".b.freeze

  MULTI_DOCUMENT_TABLES = {
    "the_rejections_are_in_a_second_document" => %(---\n#{TABLE_HEAD}---\n#{ROUND6_LISTED}),
    "an_empty_rejections_document_is_followed_by_a_listed_one" => %(rejections: {}\n---\n#{ROUND6_LISTED}),
    "a_document_end_marker_is_followed_by_a_listed_document" => %(#{TABLE_HEAD}...\n---\n#{ROUND6_LISTED}),
    "a_valid_table_is_followed_by_a_document_with_a_syntax_error" => %(#{ROUND6_TABLE}---\nrejections: {edits: [\n),
    "the_same_table_is_written_as_two_documents" => %(#{ROUND6_TABLE}---\n#{ROUND6_TABLE}),
    "a_valid_table_is_followed_by_an_empty_second_document" => %(#{ROUND6_TABLE}---\n)
  }.freeze

  MULTI_DOCUMENT_TABLES.each do |name, yaml|
    define_method("test_construction_refuses_a_multi_document_table_where_#{name}") do
      assert_table_refused_with_the_fixed_message(yaml)
    end
  end

  def test_a_single_document_with_an_explicit_start_marker_constructs_and_rejects_the_listed_claim
    [ %(---\n#{ROUND6_TABLE}), %(---\n#{ROUND6_TABLE}...\n), %(#{ROUND6_TABLE}...\n) ].each do |yaml|
      with_table_text(yaml) do |path|
        assert_round6_claim_is_rejected(path, Factory.claim(identifier: ROUND6_KEY))
      end
    end
  end

  # A leading UTF-8 byte order mark is not part of the table: the table reads
  # as it would without it. It must never hide the `rejections` key.
  def test_a_table_with_a_leading_utf8_bom_constructs_and_rejects_the_listed_claim
    with_table_text(UTF8_BOM + ROUND6_TABLE.b) do |path|
      assert_equal UTF8_BOM, File.binread(path, 3)
      assert_round6_claim_is_rejected(path, Factory.claim(identifier: ROUND6_KEY))
    end
  end

  def test_the_shipped_table_with_a_leading_utf8_bom_still_rejects_its_listed_claims
    shipped = File.binread(Corvid::Rcm::FixtureClearinghouseClient::ACKNOWLEDGMENT_TABLE)

    with_table_text(UTF8_BOM + shipped) do |path|
      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)

      %w[CLM-RJ-0001 CLM-RJ-0002 CLM-RJ-0003].each do |claim_id|
        claim = Factory.claim(identifier: claim_id)
        expected = @client.validate_claim(claim)
        validation = client.validate_claim(claim)

        refute validation.valid?, "#{claim_id} is listed in the shipped table, with or without a BOM"
        refute validation.incomplete?
        assert_equal expected.edits, validation.edits

        ack = client.submit_claim(claim)

        assert ack.rejected?, "#{claim_id} must be rejected on submit, with or without a BOM"
        assert_equal expected.edits, ack.edits
      end
    end
  end

  # Whatever stops the table from being read, construction raises the one
  # fixed ArgumentError: never TypeError, a system call error or a stack
  # error, and never a message carrying text from the table or its path.
  UNREADABLE_TABLES = {
    "a_float_tagged_value_is_not_a_number" => %(#{TABLE_HEAD}x: !!float abc\n#{ROUND6_LISTED}),
    "a_float_tagged_value_is_an_empty_string" => %(#{TABLE_HEAD}x: !!float ""\n#{ROUND6_LISTED}),
    "a_quoted_rejection_key_is_tagged_float" => %(#{TABLE_HEAD}rejections:\n  !!float "#{ROUND6_KEY}": #{ROUND6_ENTRY}\n),
    "a_quoted_numeric_rejection_key_is_tagged_float" => %(#{TABLE_HEAD}rejections:\n  !!float "1.5": #{ROUND6_ENTRY}\n),
    "a_root_key_is_tagged_float" => %(#{TABLE_HEAD}!!float x: 1\n#{ROUND6_LISTED}),
    "a_numeric_root_key_is_tagged_float" => %(#{TABLE_HEAD}!!float 1.5: 1\n#{ROUND6_LISTED})
  }.freeze

  UNREADABLE_TABLES.each do |name, yaml|
    define_method("test_construction_raises_the_fixed_error_where_#{name}") do
      assert_table_refused_with_the_fixed_message(yaml)
    end
  end

  def test_construction_raises_the_fixed_error_for_a_missing_table_and_never_names_its_path
    Dir.mktmpdir("ack_table_dir") do |dir|
      path = File.join(dir, "SYN-SECRET-PATH", "no_such_table.yml")

      assert_path_refused_with_the_fixed_message(path, absent: [ "SYN-SECRET-PATH", "no_such_table", dir ])
    end
  end

  def test_construction_raises_the_fixed_error_for_a_directory_and_never_names_its_path
    Dir.mktmpdir("SYN-SECRET-PATH") do |dir|
      assert_path_refused_with_the_fixed_message(dir, absent: [ "SYN-SECRET-PATH", dir ])
    end
  end

  def test_construction_raises_the_fixed_error_for_a_value_nested_five_thousand_levels_deep
    assert_table_refused_with_the_fixed_message(%(#{TABLE_HEAD}x: #{'[' * 5000}#{']' * 5000}\n#{ROUND6_LISTED}))
  end

  def test_construction_raises_the_fixed_error_for_an_entry_nested_five_thousand_levels_deep
    assert_table_refused_with_the_fixed_message(
      %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": {edits: #{'[' * 5000}#{']' * 5000}}\n)
    )
  end

  # No node in the table carries an explicit tag: not a root value, not an
  # entry, not an edit, not an edit field. A tag changes what the text loads
  # as, so the table is not what it reads as.
  TAGGED_TABLES = {
    "a_root_value_is_tagged_hash_with_ivars" => %(#{TABLE_HEAD}default_outcome: !ruby/hash-with-ivars {}\n#{ROUND6_LISTED}),
    "an_entry_is_tagged_hash_with_ivars" => %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": !ruby/hash-with-ivars {}\n),
    "an_entry_is_tagged_hash_with_ivars_and_carries_ivars" =>
      %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": !ruby/hash-with-ivars {ivars: {"@a": 1}}\n),
    "an_entry_is_tagged_hash_with_ivars_with_elements_and_ivars" =>
      %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": !ruby/hash-with-ivars {elements: #{ROUND6_ENTRY}, ivars: {"@a": 1}}\n),
    "an_entry_is_tagged_ruby_object_hash" => %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": !ruby/object:Hash {}\n),
    "an_entry_is_tagged_ruby_object_hash_with_edits" =>
      %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": !ruby/object:Hash #{ROUND6_ENTRY}\n),
    "a_root_value_is_tagged_ruby_set" => %(#{TABLE_HEAD}default_outcome: !ruby/set {}\n#{ROUND6_LISTED}),
    "an_entry_is_tagged_ruby_set" => %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": !ruby/set {}\n),
    "a_root_value_is_tagged_omap" => %(#{TABLE_HEAD}default_outcome: !!omap []\n#{ROUND6_LISTED}),
    "an_entry_is_tagged_omap" =>
      %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": !!omap [{edits: [{code: "A1:1", description: "synthetic edit"}]}]\n),
    "a_root_value_is_tagged_str" => %(default_transaction_set: !!str "277CA"\n#{ROUND6_LISTED}),
    "an_edit_description_is_tagged_str" =>
      %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": {edits: [{code: "A1:1", description: !!str "synthetic edit"}]}\n),
    "an_unquoted_number_is_tagged_str" => %(#{TABLE_HEAD}default_outcome: !!str 12\n#{ROUND6_LISTED}),
    "an_edit_mapping_has_a_local_tag" =>
      %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": {edits: [!foo {code: "A1:1", description: "synthetic edit"}]}\n),
    "the_edits_sequence_has_a_local_tag" =>
      %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": {edits: !foo [{code: "A1:1", description: "synthetic edit"}]}\n),
    "an_edit_code_is_tagged_binary" =>
      %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": {edits: [{code: !!binary "QTE6MQ==", description: "synthetic edit"}]}\n),
    "a_key_inside_an_entry_is_tagged_str" =>
      %(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": {!!str edits: [{code: "A1:1", description: "synthetic edit"}]}\n)
  }.freeze

  TAGGED_TABLES.each do |name, yaml|
    define_method("test_construction_refuses_a_tagged_table_where_#{name}") do
      assert_table_refused_with_the_fixed_message(yaml)
    end
  end

  # -- identifiers are compared as UTF-8 text (#738 round 6) -------------------
  #
  # A claim is listed when its identifier, read as UTF-8, is a table key. The
  # same text under another encoding label is the same claim. An identifier
  # that cannot be read as UTF-8 names no claim: both calls raise, and nothing
  # is recorded.

  ACCENTED_KEY = "CLM-SYN-é"
  ACCENTED_TABLE = %(#{TABLE_HEAD}rejections:\n  "#{ACCENTED_KEY}": #{ROUND6_ENTRY}\n).freeze

  def test_a_utf8_identifier_matches_its_accented_table_key
    with_table_text(ACCENTED_TABLE) do |path|
      assert_round6_claim_is_rejected(path, Factory.claim(identifier: ACCENTED_KEY))
    end
  end

  def test_an_identifier_with_the_same_bytes_labelled_binary_is_the_same_claim
    identifier = ACCENTED_KEY.b

    assert_equal Encoding::BINARY, identifier.encoding
    assert_equal ACCENTED_KEY.bytes, identifier.bytes
    with_table_text(ACCENTED_TABLE) do |path|
      assert_round6_claim_is_rejected(path, Factory.claim(identifier: identifier))
    end
  end

  def test_an_identifier_with_the_same_character_in_iso_8859_1_is_the_same_claim
    identifier = "CLM-SYN-\xE9".b.force_encoding(Encoding::ISO_8859_1)

    assert_equal ACCENTED_KEY, identifier.encode(Encoding::UTF_8)
    with_table_text(ACCENTED_TABLE) do |path|
      assert_round6_claim_is_rejected(path, Factory.claim(identifier: identifier))
    end
  end

  UNREADABLE_IDENTIFIERS = {
    "invalid_utf8_bytes_labelled_binary" => -> { "CLM-\xFF".b },
    "invalid_utf8_bytes_labelled_utf8" => -> { "CLM-\xFF".b.force_encoding(Encoding::UTF_8) },
    "a_truncated_utf8_sequence_labelled_binary" => -> { "CLM-SYN-\xC3".b }
  }.freeze

  UNREADABLE_IDENTIFIERS.each do |name, build|
    define_method("test_validate_claim_raises_for_an_identifier_with_#{name}") do
      [ @client, accented_table_client ].each do |client|
        result = nil

        error = assert_raises(ArgumentError) { result = client.validate_claim(Factory.claim(identifier: build.call)) }

        assert_kind_of ArgumentError, error
        assert_nil result, "no ClaimValidation may be returned for an identifier that is not UTF-8 text"
        assert_empty client.submitted
      end
    end

    define_method("test_submit_claim_raises_and_records_nothing_for_an_identifier_with_#{name}") do
      [ @client, accented_table_client ].each do |client|
        ack = nil

        error = assert_raises(ArgumentError) { ack = client.submit_claim(Factory.claim(identifier: build.call)) }

        assert_kind_of ArgumentError, error
        assert_nil ack, "a claim whose identifier is not UTF-8 text is never acknowledged"
        assert_empty client.submitted, "a claim whose identifier is not UTF-8 text is never submitted"
      end
    end
  end

  # A submission that cannot name its claim cannot be acknowledged or routed.
  def test_submit_claim_raises_and_records_nothing_for_a_nil_or_blank_identifier
    [ nil, "", "   ", " ", "​" ].each do |identifier|
      ack = nil

      assert_raises(ArgumentError, "identifier #{identifier.inspect}") do
        ack = @client.submit_claim(Factory.claim(identifier: identifier))
      end
      assert_nil ack, "no Acknowledgment may be returned for identifier #{identifier.inspect}"
      assert_empty @client.submitted, "identifier #{identifier.inspect} must record nothing"
    end
  end

  def test_submit_claim_raises_for_a_blank_identifier_even_when_the_claim_has_no_billing_npi
    [ nil, "", "   " ].each do |identifier|
      assert_raises(ArgumentError, "identifier #{identifier.inspect}") do
        @client.submit_claim(Factory.claim(identifier: identifier, billing_provider_npi: nil))
      end
    end
    assert_empty @client.submitted
  end

  # -- canned edits the table cannot supply (#738 round 6) ---------------------
  #
  # `corvid:validation_incomplete` is Corvid's own code for "could not
  # determine". A table that spells it as a canned edit has no usable edit:
  # it must not turn a broken table into a rejection that looks determined,
  # and it is never submitted.
  # The same text as `PLANTED_TABLE_TEXT`, which `assert_validation_incomplete`
  # keeps out of every incomplete answer.
  ROUND6_PLANTED_TEXT = "SYN-PLANTED-TABLE-738"

  UNUSABLE_CANNED_ENTRIES = {
    "an_edit_uses_the_reserved_incomplete_code" =>
      %({edits: [{code: "corvid:validation_incomplete", description: "#{ROUND6_PLANTED_TEXT}"}]}),
    "one_edit_of_two_uses_the_reserved_incomplete_code" =>
      %({edits: [{code: "A1:1", description: "synthetic edit"}, ) +
      %({code: "corvid:validation_incomplete", description: "#{ROUND6_PLANTED_TEXT}"}]}),
    "an_edit_code_is_an_unquoted_boolean" => %({edits: [{code: NO, description: "#{ROUND6_PLANTED_TEXT}"}]}),
    "an_edit_code_is_an_integer" => %({edits: [{code: 0, description: "#{ROUND6_PLANTED_TEXT}"}]}),
    "an_edit_description_is_an_integer" => %({edits: [{code: "A1:1", description: 12}]}),
    "an_edit_code_is_a_mapping" => %({edits: [{code: {a: 1}, description: "#{ROUND6_PLANTED_TEXT}"}]}),
    "an_edit_description_is_a_sequence" => %({edits: [{code: "A1:1", description: ["#{ROUND6_PLANTED_TEXT}"]}]}),
    "the_transaction_set_is_a_sequence" =>
      %({transaction_set: [1], edits: [{code: "A1:1", description: "#{ROUND6_PLANTED_TEXT}"}]}),
    "the_transaction_set_is_an_integer" =>
      %({transaction_set: 999, edits: [{code: "A1:1", description: "#{ROUND6_PLANTED_TEXT}"}]})
  }.freeze

  UNUSABLE_CANNED_ENTRIES.each do |name, entry|
    define_method("test_a_listed_claim_is_an_unusable_canned_rejection_where_#{name}") do
      assert_unusable_canned_rejection(entry)
    end
  end

  # -- the table cannot be changed through an answer (#738 round 6) ------------

  def test_a_validation_edit_code_is_frozen_and_the_next_validation_is_unchanged
    with_table_text(ROUND6_TABLE) do |path|
      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
      claim = Factory.claim(identifier: ROUND6_KEY)
      first = client.validate_claim(claim).edits.first

      assert_predicate first.code, :frozen?
      assert_raises(FrozenError) { first.code.replace("corvid:validation_incomplete") }
      assert_raises(FrozenError) { first.code << "X" }

      again = client.validate_claim(claim)

      refute again.valid?
      refute again.incomplete?, "an answer must not be able to turn the next one into 'could not determine'"
      assert_equal [ edit(ROUND6_EDIT_CODE, ROUND6_EDIT_DESCRIPTION, nil, "claim") ], again.edits
    end
  end

  def test_every_string_in_a_canned_edit_from_the_shipped_table_is_frozen
    %w[CLM-RJ-0001 CLM-RJ-0002 CLM-RJ-0003].each do |claim_id|
      claim = Factory.claim(identifier: claim_id)
      before = @client.validate_claim(claim).edits.map(&:to_h)

      (@client.validate_claim(claim).edits + @client.submit_claim(claim).edits).each do |canned|
        [ canned.code, canned.description, canned.element, canned.level ].each do |text|
          assert_predicate text, :frozen?, "#{claim_id}: #{text.inspect} can be mutated through an answer"
        end
      end
      assert_equal before, @client.validate_claim(claim).edits.map(&:to_h)
    end
  end

  def test_a_rejection_transaction_set_is_frozen_and_the_next_rejection_is_unchanged
    claim = Factory.claim(identifier: "CLM-RJ-0002")
    transaction_set = @client.submit_claim(claim).transaction_set

    assert_equal "999", transaction_set
    assert_raises(FrozenError) { transaction_set.replace("277CA") }
    assert_equal "999", @client.submit_claim(claim).transaction_set
  end

  # -- remittances -----------------------------------------------------------

  def test_it_returns_every_scenario_in_a_stable_order
    identifiers = @client.fetch_remittances.map(&:remittance_identifier)

    assert_equal Corvid::Rcm::FixtureClearinghouseClient::SCENARIOS.length, identifiers.length
    assert_equal identifiers, @client.fetch_remittances.map(&:remittance_identifier)
  end

  def test_it_covers_every_required_phase_0_scenario
    codes = @client.fetch_remittances.flat_map { |rem| rem.claims.flat_map(&:adjustment_codes) }.uniq

    %w[CO-45 PR-1 PR-2 PR-3 CO-16 CO-18 CO-29 CO-50 CO-97 CO-197 CO-234].each do |code|
      assert_includes codes, code
    end
  end

  # Same keyword as `Corvid::Adapters::Base#fetch_remittances`, so a caller
  # written against the adapter contract is not refused with ArgumentError.
  def test_remittances_can_be_filtered_by_a_payment_date_range
    assert_empty @client.fetch_remittances(date_range: Date.new(2026, 10, 1)..Date.new(2026, 10, 31))
    refute_empty @client.fetch_remittances(date_range: Date.new(2026, 9, 1)..Date.new(2026, 9, 30))
    refute_empty @client.fetch_remittances(date_range: Date.new(2026, 9, 1)..)
  end

  def test_the_seam_takes_the_same_keyword_as_the_adapter_contract
    seam = Corvid::Rcm::ClearinghouseClient.instance_method(:fetch_remittances).parameters
    adapter = Corvid::Adapters::Base.instance_method(:fetch_remittances).parameters

    assert_equal adapter, seam
  end

  def test_a_single_scenario_can_be_fetched_by_name
    remittance = @client.remittance("denial_duplicate_co18")

    assert_equal [ "CO-18" ], remittance.claims.first.adjustment_codes
  end

  def test_an_unknown_scenario_fails_loudly
    assert_raises(ArgumentError) { @client.remittance("no_such_scenario") }
  end

  def test_the_scenario_list_can_be_narrowed
    client = Corvid::Rcm::FixtureClearinghouseClient.new(scenarios: %w[clean_full_pay], clock: FIXED_CLOCK)

    assert_equal 1, client.fetch_remittances.length
  end

  # -- the two vocabularies stay apart ---------------------------------------

  def test_a_denial_arrives_on_the_835_and_a_rejection_never_does
    denial = @client.remittance("denial_medical_necessity_co50").claims.first

    assert denial.adjudicated?
    assert denial.denied?

    rejection = @client.submit_claim(Factory.claim(identifier: "CLM-RJ-0001"))
    refute_respond_to rejection, :adjudicated?
  end

  private

  CLM_RJ_0001_ENTRY_BODY_INDENT = "          "

  # A distinctive value planted in each broken table. It must never reach a
  # validation edit, and neither may the text of the exception that the
  # broken table causes.
  PLANTED_TABLE_TEXT = "SYN-PLANTED-TABLE-738"
  LEAKED_FAILURE_TEXT = [
    PLANTED_TABLE_TEXT,
    "canned rejection has no usable edit",
    "key not found"
  ].freeze

  def assert_broken_clm_rj_0001_rejection_table_fails_closed(rejection_body)
    indented_body = indent_clm_rj_0001_entry_body(rejection_body)

    table = Tempfile.new([ "broken_ack_table", ".yml" ])
    table.write(<<~YAML)
      default_transaction_set: "#{PLANTED_TABLE_TEXT}"
      rejections:
        "CLM-RJ-0001":
    YAML
    table.write(indented_body)
    table.close

    parsed = YAML.safe_load_file(table.path)
    entry = parsed.fetch("rejections").fetch("CLM-RJ-0001")
    if rejection_body.strip.empty?
      assert_nil entry
    else
      assert_instance_of Hash, entry
      expected_entry = YAML.safe_load(indented_body)
      expected_entry.each do |key, value|
        assert_equal value, entry[key], "rejections['CLM-RJ-0001'][#{key.inspect}]"
      end
    end

    claim = Factory.claim(identifier: "CLM-RJ-0001")

    validate_client = Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: table.path,
      clock: FIXED_CLOCK
    )
    # Validation that cannot be completed answers "not valid" with a named
    # reason: never "valid", never an exception.
    assert_validation_incomplete(validate_client.validate_claim(claim), claim, validate_client)
    assert_empty validate_client.submitted

    # Submission is unchanged: the same broken table still raises.

    submit_client = Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: table.path,
      clock: FIXED_CLOCK
    )
    submit_error = assert_raises(ArgumentError) { submit_client.submit_claim(claim) }

    refute_instance_of Corvid::Rcm::ClaimValidation, submit_error
    refute_includes submit_error.message, "CLM-RJ-0001"
    assert_empty submit_client.submitted
  ensure
    table&.unlink
  end

  # The answer for a claim whose edits could not be computed: "could not
  # determine", told apart from "determined no" by `incomplete?`. The one
  # edit is fixed text, so it repeats neither the claim identifier nor
  # anything from the failure (the exception message, the broken table).
  #
  # It routes like any other rejection: to rework, fix and resubmit. It is
  # never submitted and never a denial.
  def assert_validation_incomplete(validation, claim, client)
    incomplete_edit = Corvid::Rcm::ClaimValidation::INCOMPLETE_EDIT

    assert_instance_of Corvid::Rcm::ClaimValidation, validation
    assert_equal false, validation.valid
    refute validation.valid?
    assert_equal claim.identifier, validation.claim_identifier
    assert_equal [ incomplete_edit ], validation.edits
    assert validation.incomplete?, "a validation that could not be completed must say so"
    assert_empty client.submitted, "a claim whose validation is incomplete is never submitted"
    refute_includes client.submitted, claim

    validation.edits.each do |incomplete|
      assert_equal "corvid:validation_incomplete", incomplete.code
      refute_includes incomplete.description, claim.identifier

      [ incomplete.code, incomplete.description, incomplete.element ].compact.each do |text|
        LEAKED_FAILURE_TEXT.each { |leak| refute_includes text, leak }
        refute_match(/denied|denial/i, text, "an incomplete validation is never worded as a denial")
      end
    end

    ack = validation.to_acknowledgment

    assert ack.rejected?
    assert_equal :fix_and_resubmit, ack.disposition
    assert_equal :claim_rework, ack.work_queue
    assert_equal "validation", ack.transaction_set
    assert_equal [ incomplete_edit ], ack.edits
    refute ack.accepted?
    refute_respond_to ack, :denied?, "an incomplete validation must never answer a denial question"
    ack.reasons.each { |reason| refute_match(/denied|denial/i, reason) }
    assert_empty client.submitted, "routing an incomplete validation submits nothing"
  end

  AMBIGUOUS_KEY_A = "CLM-AMB-0001"
  AMBIGUOUS_KEY_B = "CLM-AMB-0002"
  AMBIGUOUS_KEY_TEXTS = [ AMBIGUOUS_KEY_A, AMBIGUOUS_KEY_B ].freeze

  # A usable canned rejection entry body, indented `indent` columns measured
  # from the table's root (a heredoc interpolation keeps its own indent).
  def ambiguous_entry(indent)
    pad = " " * indent
    [
      "#{pad}transaction_set: \"277CA\"",
      "#{pad}edits:",
      "#{pad}  - code: \"SYN:AMB\"",
      "#{pad}    description: \"Synthetic canned rejection in a table that cannot be indexed.\"",
      "#{pad}    element: \"NM1*85 billing provider\"",
      "#{pad}    level: claim"
    ].join("\n")
  end

  # Building a client from `yaml` raises ArgumentError, and the message
  # repeats none of the key texts written in the table.
  def assert_ambiguous_table_refuses_construction(yaml, key_texts: AMBIGUOUS_KEY_TEXTS)
    table = Tempfile.new([ "ambiguous_ack_table", ".yml" ])
    table.write(yaml)
    table.close

    client = nil
    error = assert_raises(ArgumentError) do
      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: table.path, clock: FIXED_CLOCK)
    end

    assert_nil client, "no client may exist for a table that cannot be indexed unambiguously"
    key_texts.each { |text| refute_includes error.message, text }
  ensure
    table&.unlink
  end

  def indent_clm_rj_0001_entry_body(rejection_body)
    rejection_body.lines.map do |line|
      content = line.chomp
      content.empty? ? "\n" : "#{CLM_RJ_0001_ENTRY_BODY_INDENT}#{content}\n"
    end.join
  end

  # A table whose only rejection is listed under the key written as
  # `key_source`: YAML source text, quotes included (`'"2001"'`, `"'2001'"`),
  # or unquoted for a table that must be refused.
  def literal_key_table_yaml(key_source)
    <<~YAML
      default_transaction_set: "277CA"
      rejections:
        #{key_source}:
          transaction_set: "277CA"
          edits:
            - code: "SYN:KEY"
              description: "#{LITERAL_KEY_EDIT_DESCRIPTION}"
              element: "NM1*85 billing provider"
              level: claim
    YAML
  end

  # Writes `literal_key_table_yaml(key_source)` and yields its path.
  def with_literal_key_rejection_table(key_source)
    table = Tempfile.new([ "literal_key_ack_table", ".yml" ])
    table.write(literal_key_table_yaml(key_source))
    table.close
    yield table.path
  ensure
    table&.unlink
  end

  def literal_key_edit
    edit("SYN:KEY", LITERAL_KEY_EDIT_DESCRIPTION, "NM1*85 billing provider", "claim")
  end

  def assert_claim_clean_against_literal_key_table(key_source, identifier)
    with_literal_key_rejection_table(key_source) do |path|
      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
      claim = Factory.claim(identifier: identifier)

      refute_nil claim.billing_provider_npi
      validation = client.validate_claim(claim)

      assert validation.valid?, "key #{key_source} is not the text #{identifier.inspect}; that claim is not listed"
      assert_empty validation.edits
      assert_equal identifier, validation.claim_identifier
      assert_empty client.submitted

      ack = client.submit_claim(claim)

      assert ack.accepted?
      assert_empty ack.edits
    end
  end

  # A client whose clock raises cannot build an acknowledgment: `submit_claim`
  # re-raises the clock's error and the claim is not recorded as submitted.
  def assert_submit_records_nothing_when_the_clock_raises(claim)
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: -> { raise "synthetic clock failure" })
    ack = nil

    error = assert_raises(RuntimeError) { ack = client.submit_claim(claim) }

    assert_instance_of RuntimeError, error
    assert_equal "synthetic clock failure", error.message
    assert_nil ack
    assert_empty client.submitted, "a claim with no acknowledgment was not submitted"
  end

  # Writes `text` byte for byte (a BOM or other bytes survive) and yields
  # the path.
  def with_table_text(text)
    table = Tempfile.new([ "round6_ack_table", ".yml" ])
    table.close
    File.binwrite(table.path, text)
    yield table.path
  ensure
    table&.unlink
  end

  def accented_table_client
    with_table_text(ACCENTED_TABLE) do |path|
      Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
    end
  end

  # Construction from `yaml` raises ArgumentError whose message is exactly
  # the fixed text, so it can carry nothing from the table.
  def assert_table_refused_with_the_fixed_message(yaml, absent: ROUND6_ABSENT_TEXTS)
    assert_ambiguous_table_refuses_construction(yaml, key_texts: absent)
    with_table_text(yaml) { |path| assert_path_refused_with_the_fixed_message(path, absent: absent + [ path ]) }
  end

  def assert_path_refused_with_the_fixed_message(path, absent:)
    client = nil
    error = assert_raises(ArgumentError) do
      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
    end

    assert_nil client, "no client may exist for a table that cannot be read"
    assert_instance_of ArgumentError, error
    assert_equal REFUSED_TABLE_MESSAGE, error.message
    absent.each { |text| refute_includes error.message, text }
  end

  # The claim is listed in the table at `path` with the one round-6 edit:
  # "determined no" on validate, rejected and recorded once on submit.
  def assert_round6_claim_is_rejected(path, claim)
    client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
    expected = [ edit(ROUND6_EDIT_CODE, ROUND6_EDIT_DESCRIPTION, nil, "claim") ]

    refute_nil claim.billing_provider_npi
    validation = client.validate_claim(claim)

    refute validation.valid?, "a listed claim must not validate clean"
    refute validation.incomplete?
    assert_equal expected, validation.edits
    assert_empty client.submitted

    ack = client.submit_claim(claim)

    assert ack.rejected?, "a listed claim must not be accepted"
    assert_equal expected, ack.edits
    assert_equal :claim_rework, ack.work_queue
    assert_equal 1, client.submitted.size
  end

  # `"CLM-SYN-0001": <entry>` is listed but has no usable canned edit:
  # validation answers "could not determine", submission raises and records
  # nothing, and neither repeats the claim identifier or the table's text.
  def assert_unusable_canned_rejection(entry)
    with_table_text(%(#{TABLE_HEAD}rejections:\n  "#{ROUND6_KEY}": #{entry}\n)) do |path|
      claim = Factory.claim(identifier: ROUND6_KEY)
      validate_client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)

      assert_validation_incomplete(validate_client.validate_claim(claim), claim, validate_client)

      submit_client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
      ack = nil
      error = assert_raises(ArgumentError) { ack = submit_client.submit_claim(claim) }

      assert_nil ack
      refute_includes error.message, ROUND6_KEY
      refute_includes error.message, PLANTED_TABLE_TEXT
      assert_empty submit_client.submitted, "a claim with no usable canned edit is never submitted"
    end
  end

  def edit(code, description, element, level)
    Corvid::Rcm::AcknowledgmentEdit.new(
      code: code,
      description: description,
      element: element,
      level: level
    )
  end
end
