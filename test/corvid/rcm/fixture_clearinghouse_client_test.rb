# frozen_string_literal: true

require "minitest/autorun"
require "tempfile"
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
        CLM-RJ-0001:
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
    assert_validation_incomplete(client.validate_claim(claim), claim)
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

  def test_rejection_table_integer_yaml_key_matches_string_claim_identifier
    table = Tempfile.new([ "integer_key_ack_table", ".yml" ])
    table.write(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        2001:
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

  # -- rejection keys match by their literal YAML text (#738 round 2) ---------
  #
  # A `rejections:` key names a claim by the text written in the file, never
  # by the value YAML types that text into. Each key below is unquoted in the
  # table; the comment is what Psych would turn it into.
  LITERAL_TEXT_REJECTION_KEYS = [
    "0012345", # octal integer 5349
    "12_345",  # integer 12345
    "0x1F",    # hexadecimal integer 31
    "1.50",    # float 1.5
    "NO"       # boolean false
  ].freeze
  LITERAL_KEY_EDIT_DESCRIPTION = "Synthetic canned rejection for a literal-text YAML rejection key."

  LITERAL_TEXT_REJECTION_KEYS.each do |key|
    define_method("test_unquoted_rejection_key_#{key}_matches_claim_identifier_by_literal_text") do
      with_literal_key_rejection_table(key) do |path|
        claim = Factory.claim(identifier: key)

        validate_client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
        validation = validate_client.validate_claim(claim)

        refute validation.valid?, "claim #{key.inspect} is listed under the unquoted key #{key}; it must not validate clean"
        assert_equal [ literal_key_edit ], validation.edits
        assert_equal key, validation.claim_identifier
        assert_empty validate_client.submitted

        submit_client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
        ack = submit_client.submit_claim(claim)

        assert ack.rejected?, "claim #{key.inspect} is listed under the unquoted key #{key}; it must not be accepted"
        assert_equal [ literal_key_edit ], ack.edits
        assert_equal key, ack.claim_identifier
      end
    end
  end

  def test_unquoted_octal_looking_rejection_key_does_not_match_its_yaml_integer_value
    assert_claim_clean_against_literal_key_table("0012345", "5349")
  end

  def test_unquoted_decimal_rejection_key_does_not_match_its_yaml_float_value
    assert_claim_clean_against_literal_key_table("1.50", "1.5")
  end

  def test_unquoted_tilde_rejection_key_matches_only_the_literal_tilde_identifier
    with_literal_key_rejection_table("~") do |path|
      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)

      tilde = client.validate_claim(Factory.claim(identifier: "~"))

      refute tilde.valid?, "the key is the literal text ~, so claim \"~\" is listed"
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
    with_literal_key_rejection_table("~") do |path|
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
          #{AMBIGUOUS_KEY_A}:
      #{ambiguous_entry(10)}
        #{AMBIGUOUS_KEY_B}:
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_merge_key_sequence_inside_rejections_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        <<:
          - #{AMBIGUOUS_KEY_A}:
      #{ambiguous_entry(14)}
        #{AMBIGUOUS_KEY_B}:
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_quoted_merge_key_inside_rejections_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        "<<":
          #{AMBIGUOUS_KEY_A}:
      #{ambiguous_entry(10)}
        #{AMBIGUOUS_KEY_B}:
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_binary_tagged_rejection_key_refuses_construction
    encoded = [ AMBIGUOUS_KEY_A ].pack("m0")

    assert_ambiguous_table_refuses_construction(<<~YAML, key_texts: AMBIGUOUS_KEY_TEXTS + [ encoded ])
      default_transaction_set: "277CA"
      rejections:
        !!binary #{encoded}:
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_str_tagged_rejection_key_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        !!str #{AMBIGUOUS_KEY_A}:
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_duplicate_root_rejections_key_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        #{AMBIGUOUS_KEY_A}:
      #{ambiguous_entry(8)}
      rejections:
        #{AMBIGUOUS_KEY_B}:
      #{ambiguous_entry(8)}
    YAML
  end

  def test_a_root_level_merge_key_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        #{AMBIGUOUS_KEY_B}:
      #{ambiguous_entry(8)}
      <<:
        rejections:
          #{AMBIGUOUS_KEY_A}:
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
        #{AMBIGUOUS_KEY_A}:
      #{ambiguous_entry(4)}
    YAML
  end

  def test_a_binary_tagged_root_rejections_key_as_the_only_root_key_refuses_construction
    encoded = [ "rejections" ].pack("m0")

    assert_ambiguous_table_refuses_construction(<<~YAML, key_texts: AMBIGUOUS_KEY_TEXTS + [ encoded ])
      !!binary #{encoded}:
        #{AMBIGUOUS_KEY_A}: {edits: [{code: "SYN:AMB", description: "Synthetic ambiguous-table edit."}]}
    YAML
  end

  def test_a_str_tagged_root_rejections_key_refuses_construction
    assert_ambiguous_table_refuses_construction(<<~YAML)
      default_transaction_set: "277CA"
      !!str rejections:
        #{AMBIGUOUS_KEY_A}:
      #{ambiguous_entry(4)}
    YAML
  end

  def test_a_tagged_root_key_other_than_rejections_refuses_construction
    tagged = "default_transaction_set"

    assert_ambiguous_table_refuses_construction(<<~YAML, key_texts: AMBIGUOUS_KEY_TEXTS + [ tagged ])
      !!str #{tagged}: "277CA"
      rejections:
        #{AMBIGUOUS_KEY_A}:
      #{ambiguous_entry(4)}
    YAML
  end

  # The premise of the round: the loaded table does have a `rejections` key
  # holding the claim, so "the node walk found none" cannot mean "none listed".
  def test_a_binary_tagged_root_key_safe_loads_as_a_rejections_key
    loaded = YAML.safe_load(<<~YAML)
      !!binary #{[ 'rejections' ].pack('m0')}:
        #{AMBIGUOUS_KEY_A}: {edits: [{code: "SYN:AMB", description: "Synthetic ambiguous-table edit."}]}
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
        CLM-RJ-0002:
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
        CLM-RJ-0001:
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
    assert_validation_incomplete(validate_client.validate_claim(claim), claim)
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
  def assert_validation_incomplete(validation, claim)
    incomplete_edit = Corvid::Rcm::ClaimValidation::INCOMPLETE_EDIT

    assert_instance_of Corvid::Rcm::ClaimValidation, validation
    assert_equal false, validation.valid
    refute validation.valid?
    assert_equal claim.identifier, validation.claim_identifier
    assert_equal [ incomplete_edit ], validation.edits
    assert validation.incomplete?, "a validation that could not be completed must say so"

    validation.edits.each do |incomplete|
      assert_equal "corvid:validation_incomplete", incomplete.code
      refute_includes incomplete.description, claim.identifier

      [ incomplete.code, incomplete.description, incomplete.element ].compact.each do |text|
        LEAKED_FAILURE_TEXT.each { |leak| refute_includes text, leak }
      end
    end

    ack = validation.to_acknowledgment

    assert ack.rejected?
    assert_equal :fix_and_resubmit, ack.disposition
    assert_equal :claim_rework, ack.work_queue
    assert_equal "validation", ack.transaction_set
    assert_equal [ incomplete_edit ], ack.edits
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

  # Writes a table whose only rejection is listed under `key`, written
  # unquoted, and yields its path.
  def with_literal_key_rejection_table(key)
    table = Tempfile.new([ "literal_key_ack_table", ".yml" ])
    table.write(<<~YAML)
      default_transaction_set: "277CA"
      rejections:
        #{key}:
          transaction_set: "277CA"
          edits:
            - code: "SYN:KEY"
              description: "#{LITERAL_KEY_EDIT_DESCRIPTION}"
              element: "NM1*85 billing provider"
              level: claim
    YAML
    table.close
    yield table.path
  ensure
    table&.unlink
  end

  def literal_key_edit
    edit("SYN:KEY", LITERAL_KEY_EDIT_DESCRIPTION, "NM1*85 billing provider", "claim")
  end

  def assert_claim_clean_against_literal_key_table(key, identifier)
    with_literal_key_rejection_table(key) do |path|
      client = Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path, clock: FIXED_CLOCK)
      claim = Factory.claim(identifier: identifier)

      refute_nil claim.billing_provider_npi
      validation = client.validate_claim(claim)

      assert validation.valid?, "key #{key} is not the text #{identifier.inspect}; that claim is not listed"
      assert_empty validation.edits
      assert_equal identifier, validation.claim_identifier
      assert_empty client.submitted

      ack = client.submit_claim(claim)

      assert ack.accepted?
      assert_empty ack.edits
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
