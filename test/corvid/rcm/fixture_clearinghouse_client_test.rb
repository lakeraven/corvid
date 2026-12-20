# frozen_string_literal: true

require "minitest/autorun"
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

  def test_an_unknown_outcome_cannot_be_constructed
    assert_raises(ArgumentError) do
      Corvid::Rcm::Acknowledgment.new(claim_identifier: "X", trace_number: "Y", outcome: :denied)
    end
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

  # -- fetch_acknowledgments (#739) ------------------------------------------

  INVALID_SINCE_MESSAGE = "since must be a Time"

  def advancing_clock
    base = Time.utc(2026, 9, 1, 12, 0, 0)
    tick = 0
    lambda do
      time = base + (tick * 60)
      tick += 1
      time
    end
  end

  def client_with_advancing_clock
    Corvid::Rcm::FixtureClearinghouseClient.new(clock: advancing_clock)
  end

  def test_the_base_clearinghouse_client_does_not_implement_fetch_acknowledgments
    bare = Corvid::Rcm::ClearinghouseClient.new

    assert_raises(NotImplementedError) { bare.fetch_acknowledgments }
    assert_raises(NotImplementedError) { bare.fetch_acknowledgments(since: Time.utc(2026, 1, 1)) }
  end

  def test_fetch_acknowledgments_with_no_submissions_returns_empty
    client = client_with_advancing_clock

    assert_equal [], client.fetch_acknowledgments
    assert_equal [], client.fetch_acknowledgments(since: Time.utc(2026, 9, 1))
  end

  def test_later_acknowledgments_are_stamped_at_submit_and_fetch_does_not_advance_the_clock
    tick_count = 0
    base = Time.utc(2026, 9, 1, 12, 0, 0)
    clock = lambda do
      tick_count += 1
      base + ((tick_count - 1) * 60)
    end
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: clock)

    client.submit_claim(Factory.claim)
    ticks_after_submit = tick_count

    client.fetch_acknowledgments
    client.fetch_acknowledgments

    assert_equal ticks_after_submit, tick_count
  end

  def test_later_acknowledgment_received_at_is_not_before_the_immediate_acknowledgment
    client = client_with_advancing_clock

    immediate = client.submit_claim(Factory.claim)
    later = client.fetch_acknowledgments.fetch(0)

    assert_operator later.received_at, :>=, immediate.received_at
    assert_operator later.received_at, :>, immediate.received_at
  end

  def test_fetch_acknowledgments_returns_one_later_acknowledgment_per_submission_in_order
    client = client_with_advancing_clock

    client.submit_claim(Factory.claim(identifier: "CLM-CLEAN-739"))
    client.submit_claim(Factory.claim(identifier: "CLM-RJ-0001"))
    client.submit_claim(Factory.claim(identifier: "CLM-RJ-DELAYED-0001"))

    later = client.fetch_acknowledgments

    assert_equal 3, later.length
    assert_equal %w[CLM-CLEAN-739 CLM-RJ-0001 CLM-RJ-DELAYED-0001], later.map(&:claim_identifier)
  end

  def test_a_clean_claims_later_acknowledgment_is_accepted_on_277ca
    client = client_with_advancing_clock

    client.submit_claim(Factory.claim(identifier: "CLM-CLEAN-739"))
    later = client.fetch_acknowledgments.fetch(0)

    assert later.accepted?
    assert_equal "277CA", later.transaction_set
    assert_equal :awaiting_adjudication, later.disposition
  end

  def test_a_canned_rejections_later_acknowledgment_matches_the_immediate_rejection
    client = client_with_advancing_clock

    immediate = client.submit_claim(Factory.claim(identifier: "CLM-RJ-0001"))
    later = client.fetch_acknowledgments.fetch(0)

    assert later.rejected?
    assert_equal immediate.edits, later.edits
    assert_equal immediate.reasons, later.reasons
  end

  def test_delayed_rejection_claim_is_accepted_at_submit_and_rejected_on_fetch
    client = client_with_advancing_clock

    immediate = client.submit_claim(Factory.claim(identifier: "CLM-RJ-DELAYED-0001"))
    later = client.fetch_acknowledgments.fetch(0)

    assert immediate.accepted?, "immediate acknowledgment must stay accepted at the clearinghouse"
    assert_empty immediate.edits

    assert later.rejected?
    assert_equal "277CA", later.transaction_set
    assert_equal :fix_and_resubmit, later.disposition
    refute_respond_to later, :denied?

    edit = later.edits.find { |e| e.code.to_s.strip != "" && e.description.to_s.strip != "" }
    refute_nil edit, "delayed payer 277CA rejection must carry at least one edit"
  end

  def test_a_missing_billing_npi_rejection_is_never_later_accepted
    client = client_with_advancing_clock

    immediate = client.submit_claim(Factory.claim(billing_provider_npi: nil))
    later = client.fetch_acknowledgments.fetch(0)

    assert immediate.rejected?
    assert later.rejected?
    assert_equal immediate.edits, later.edits
  end

  def test_the_same_claim_identifier_submitted_twice_yields_two_later_acknowledgments
    client = client_with_advancing_clock

    client.submit_claim(Factory.claim(identifier: "CLM-DUP-739"))
    client.submit_claim(Factory.claim(identifier: "CLM-DUP-739"))

    later = client.fetch_acknowledgments

    assert_equal 2, later.length
    assert_equal %w[CLM-DUP-739 CLM-DUP-739], later.map(&:claim_identifier)
  end

  def test_fetch_acknowledgments_since_filters_by_received_at_inclusively
    client = client_with_advancing_clock

    client.submit_claim(Factory.claim(identifier: "CLM-A-739"))
    client.submit_claim(Factory.claim(identifier: "CLM-B-739"))
    client.submit_claim(Factory.claim(identifier: "CLM-C-739"))

    all_later = client.fetch_acknowledgments
    second_received_at = all_later.fetch(1).received_at

    filtered = client.fetch_acknowledgments(since: second_received_at)

    assert_equal all_later.drop(1), filtered
    assert_empty client.fetch_acknowledgments(since: all_later.last.received_at + 1)
    assert_equal all_later, client.fetch_acknowledgments(since: nil)
  end

  def test_fetch_acknowledgments_since_rejects_non_time_values
    client = client_with_advancing_clock
    client.submit_claim(Factory.claim)

    string_error = assert_raises(ArgumentError) do
      client.fetch_acknowledgments(since: "2026-09-01")
    end
    assert_equal INVALID_SINCE_MESSAGE, string_error.message

    date_error = assert_raises(ArgumentError) do
      client.fetch_acknowledgments(since: Date.new(2026, 9, 1))
    end
    assert_equal INVALID_SINCE_MESSAGE, date_error.message
  end

  def test_fetch_acknowledgments_returns_a_fresh_array_each_call
    client = client_with_advancing_clock
    client.submit_claim(Factory.claim)

    first = client.fetch_acknowledgments
    first.clear

    second = client.fetch_acknowledgments

    refute_empty second
    refute_same first, second
  end

  def test_later_acknowledgments_use_a_distinct_trace_number_without_patient_identifiers
    client = client_with_advancing_clock
    patient_identifier = "pt_trace_redaction_739"

    immediate = client.submit_claim(Factory.claim(patient_identifier: patient_identifier))
    later = client.fetch_acknowledgments.fetch(0)

    refute_equal immediate.trace_number, later.trace_number
    refute_includes immediate.trace_number, patient_identifier
    refute_includes later.trace_number, patient_identifier
  end

  def test_fixture_later_acknowledgments_leave_raw_reference_nil
    client = client_with_advancing_clock
    client.submit_claim(Factory.claim)

    client.fetch_acknowledgments.each do |ack|
      assert_nil ack.raw_reference
    end
  end

  def test_repeated_fetch_acknowledgments_return_equal_results
    client = client_with_advancing_clock
    client.submit_claim(Factory.claim(identifier: "CLM-CLEAN-739"))
    client.submit_claim(Factory.claim(identifier: "CLM-RJ-0001"))

    first = client.fetch_acknowledgments
    second = client.fetch_acknowledgments

    assert_equal first, second
  end

  def test_delayed_rejection_without_usable_edits_fails_closed_at_submit
    table = Tempfile.new([ "ack_table", ".yml" ])
    table.write(<<~YAML)
      default_outcome: accepted
      default_transaction_set: "277CA"
      rejections:
        CLM-BROKEN-DELAYED:
          delayed_rejection: true
          edits: []
    YAML
    table.close

    client = Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: table.path,
      clock: advancing_clock
    )

    assert_raises(ArgumentError) do
      client.submit_claim(Factory.claim(identifier: "CLM-BROKEN-DELAYED"))
    end
  ensure
    table&.unlink
  end

  # -- #739 review round 1 (decided rules) -----------------------------------

  DELAYED_EDIT_MESSAGE = Corvid::Rcm::FixtureClearinghouseClient::DELAYED_REJECTION_EDIT_MESSAGE
  INVALID_CLOCK_MESSAGE = "clock must return a Time"
  MISSING_NPI_EDIT = Corvid::Rcm::FixtureClearinghouseClient::MISSING_BILLING_NPI_EDIT

  def with_acknowledgment_table(yaml_body, clock: advancing_clock)
    table = Tempfile.new([ "ack_table", ".yml" ])
    table.write(yaml_body)
    table.close
    client = Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: table.path,
      clock: clock
    )
    yield client, table.path
  ensure
    table&.unlink
  end

  def test_delayed_rejection_with_missing_billing_npi_is_rejected_at_submit_and_on_fetch
    [ nil, "  " ].each do |billing_provider_npi|
      client = client_with_advancing_clock
      claim = Factory.claim(
        identifier: "CLM-RJ-DELAYED-0001",
        billing_provider_npi: billing_provider_npi
      )

      immediate = client.submit_claim(claim)
      later = client.fetch_acknowledgments.fetch(0)

      assert immediate.rejected?, "missing billing NPI must reject at submit even for delayed_rejection"
      assert later.rejected?
      assert_equal [ MISSING_NPI_EDIT ], immediate.edits
      assert_equal immediate.edits, later.edits
    end
  end

  def test_broken_delayed_rejection_argument_error_message_is_fixed_and_redacted
    claim_id = "CLM-BROKEN-MSG-739"
    patient_identifier = "pt_redact_in_delayed_error_739"

    with_acknowledgment_table(<<~YAML) do |client, _path|
      default_outcome: accepted
      default_transaction_set: "277CA"
      rejections:
        #{claim_id}:
          delayed_rejection: true
          edits: []
    YAML
      error = assert_raises(ArgumentError) do
        client.submit_claim(Factory.claim(identifier: claim_id, patient_identifier: patient_identifier))
      end

      assert_equal DELAYED_EDIT_MESSAGE, error.message
      refute_includes error.message, claim_id
      refute_includes error.message, patient_identifier
    end
  end

  def test_delayed_rejection_with_unusable_single_edit_raises_at_submit
    tables = {
      "CLM-DELAYED-BLANK-CODE-739" => <<~YAML,
        default_outcome: accepted
        default_transaction_set: "277CA"
        rejections:
          CLM-DELAYED-BLANK-CODE-739:
            delayed_rejection: true
            edits:
              - code: ""
                description: "Synthetic payer edit with an empty code."
      YAML
      "CLM-DELAYED-BLANK-DESC-739" => <<~YAML,
        default_outcome: accepted
        default_transaction_set: "277CA"
        rejections:
          CLM-DELAYED-BLANK-DESC-739:
            delayed_rejection: true
            edits:
              - code: "A7:1"
                description: "   "
      YAML
      "CLM-DELAYED-NO-CODE-739" => <<~YAML,
        default_outcome: accepted
        default_transaction_set: "277CA"
        rejections:
          CLM-DELAYED-NO-CODE-739:
            delayed_rejection: true
            edits:
              - description: "Synthetic edit missing a code key."
      YAML
      "CLM-DELAYED-NO-DESC-739" => <<~YAML
        default_outcome: accepted
        default_transaction_set: "277CA"
        rejections:
          CLM-DELAYED-NO-DESC-739:
            delayed_rejection: true
            edits:
              - code: "A7:1"
      YAML
    }

    tables.each do |claim_id, yaml_body|
      with_acknowledgment_table(yaml_body) do |client, _path|
        assert_raises(ArgumentError) do
          client.submit_claim(Factory.claim(identifier: claim_id))
        end
      end
    end
  end

  def test_raising_submit_leaves_submitted_empty_and_no_later_acknowledgment_for_that_claim
    claim_id = "CLM-RAISE-NO-RECORD-739"

    with_acknowledgment_table(<<~YAML) do |client, _path|
      default_outcome: accepted
      default_transaction_set: "277CA"
      rejections:
        #{claim_id}:
          delayed_rejection: true
          edits: []
    YAML
      assert_raises(ArgumentError) { client.submit_claim(Factory.claim(identifier: claim_id)) }
      assert_empty client.submitted
      assert_nil client.fetch_acknowledgments.find { |ack| ack.claim_identifier == claim_id }
    end

    canned_id = "CLM-CANNED-NO-DESC-739"

    with_acknowledgment_table(<<~YAML) do |client, _path|
      default_outcome: accepted
      default_transaction_set: "277CA"
      rejections:
        #{canned_id}:
          transaction_set: "277CA"
          edits:
            - code: "A7:1"
              level: claim
    YAML
      assert_raises(StandardError) { client.submit_claim(Factory.claim(identifier: canned_id)) }
      assert_empty client.submitted
      assert_nil client.fetch_acknowledgments.find { |ack| ack.claim_identifier == canned_id }
    end

    clock_calls = 0
    broken_clock = lambda do
      clock_calls += 1
      raise "clock stopped" if clock_calls > 1

      Time.utc(2026, 9, 1, 12, 0, 0)
    end
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: broken_clock)

    assert_raises(RuntimeError) { client.submit_claim(Factory.claim(identifier: "CLM-CLOCK-RAISE-739")) }
    assert_empty client.submitted
    assert_nil client.fetch_acknowledgments.find { |ack| ack.claim_identifier == "CLM-CLOCK-RAISE-739" }
  end

  def test_fetched_later_acknowledgment_edits_are_frozen_and_survive_mutation_attempts
    client = client_with_advancing_clock

    client.submit_claim(Factory.claim(identifier: "CLM-RJ-DELAYED-0001"))
    ack = client.fetch_acknowledgments.fetch(0)

    assert ack.edits.frozen?
    assert_raises(FrozenError) { ack.edits.clear }

    again = client.fetch_acknowledgments.fetch(0)
    refute_empty again.edits
    assert_equal ack.edits, again.edits
  end

  def test_invalid_clock_return_value_raises_with_fixed_message_and_records_nothing
    claim_id = "CLM-BAD-CLOCK-739"

    [ nil, "2026-09-01T12:00:00Z" ].each do |bad_time|
      client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: -> { bad_time })

      error = assert_raises(ArgumentError) do
        client.submit_claim(Factory.claim(identifier: claim_id))
      end
      assert_equal INVALID_CLOCK_MESSAGE, error.message
      assert_empty client.submitted
      assert_nil client.fetch_acknowledgments.find { |ack| ack.claim_identifier == claim_id }
    end
  end

  # -- #739 review round 2 (decided rules) -----------------------------------

  REJECTION_EDIT_MESSAGE =
    "rejection requires one or more edits, each with a non-blank code and description"
  INVALID_REJECTIONS_KEY_MESSAGE = "rejections keys must be strings"

  ACK_TABLE_HEADER = [
    "default_outcome: accepted\n",
    "default_transaction_set: \"277CA\"\n",
    "rejections:\n"
  ].freeze

  def acknowledgment_table_path(rejection_key, rejection_body_lines)
    table = Tempfile.new([ "ack_table", ".yml" ])
    table.write(ACK_TABLE_HEADER.join)
    table.write("  #{rejection_key}:\n")
    rejection_body_lines.each { |line| table.write(line) }
    table.close
    table.path
  end

  def load_acknowledgment_table(path)
    YAML.safe_load(File.read(path))
  end

  def with_literal_acknowledgment_table(rejection_key, rejection_body_lines, clock: advancing_clock)
    path = acknowledgment_table_path(rejection_key, rejection_body_lines)
    loaded = load_acknowledgment_table(path)
    yield loaded, path, Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: path,
      clock: clock
    )
  ensure
    File.unlink(path) if path && File.exist?(path)
  end

  def test_any_listed_rejection_with_empty_edits_raises_at_submit_and_records_nothing
    claim_id = "CLM-R2-EMPTY-EDITS-739"
    body = [
      "    transaction_set: \"277CA\"\n",
      "    edits: []\n"
    ]

    with_literal_acknowledgment_table(claim_id, body) do |loaded, _path, client|
      assert_equal({ "transaction_set" => "277CA", "edits" => [] }, loaded.fetch("rejections").fetch(claim_id))

      error = assert_raises(ArgumentError) { client.submit_claim(Factory.claim(identifier: claim_id)) }
      assert_equal REJECTION_EDIT_MESSAGE, error.message
      assert_empty client.submitted
      assert_nil client.fetch_acknowledgments.find { |ack| ack.claim_identifier == claim_id }
    end
  end

  def test_any_listed_rejection_with_transaction_set_only_raises_at_submit_and_records_nothing
    claim_id = "CLM-R2-999-ONLY-739"
    body = [
      "    transaction_set: \"999\"\n"
    ]

    with_literal_acknowledgment_table(claim_id, body) do |loaded, _path, client|
      assert_equal({ "transaction_set" => "999" }, loaded.fetch("rejections").fetch(claim_id))

      error = assert_raises(ArgumentError) { client.submit_claim(Factory.claim(identifier: claim_id)) }
      assert_equal REJECTION_EDIT_MESSAGE, error.message
      assert_empty client.submitted
      assert_nil client.fetch_acknowledgments.find { |ack| ack.claim_identifier == claim_id }
    end
  end

  def test_any_listed_rejection_with_null_row_raises_at_submit_and_records_nothing
    claim_id = "CLM-R2-NULL-ROW-739"
    path = acknowledgment_table_path(claim_id, [])
    loaded = load_acknowledgment_table(path)
    assert_nil loaded.fetch("rejections").fetch(claim_id)

    client = Corvid::Rcm::FixtureClearinghouseClient.new(
      acknowledgment_table: path,
      clock: advancing_clock
    )

    error = assert_raises(ArgumentError) { client.submit_claim(Factory.claim(identifier: claim_id)) }
    assert_equal REJECTION_EDIT_MESSAGE, error.message
    assert_empty client.submitted
    assert_nil client.fetch_acknowledgments.find { |ack| ack.claim_identifier == claim_id }
  ensure
    File.unlink(path) if path && File.exist?(path)
  end

  def test_delayed_rejection_with_one_good_edit_and_one_blank_code_edit_raises_at_submit
    claim_id = "CLM-R2-DELAYED-MIXED-739"
    body = [
      "    delayed_rejection: true\n",
      "    edits:\n",
      "      - code: \"A7:1\"\n",
      "        description: \"Synthetic payer edit with a usable code and description.\"\n",
      "      - code: \"\"\n",
      "        description: \"Synthetic payer edit with a blank code must fail the row.\"\n"
    ]
    expected_edits = [
      {
        "code" => "A7:1",
        "description" => "Synthetic payer edit with a usable code and description."
      },
      {
        "code" => "",
        "description" => "Synthetic payer edit with a blank code must fail the row."
      }
    ]

    with_literal_acknowledgment_table(claim_id, body) do |loaded, _path, client|
      row = loaded.fetch("rejections").fetch(claim_id)
      assert_equal true, row.fetch("delayed_rejection")
      assert_equal expected_edits, row.fetch("edits")

      error = assert_raises(ArgumentError) { client.submit_claim(Factory.claim(identifier: claim_id)) }
      assert_equal DELAYED_EDIT_MESSAGE, error.message
      assert_empty client.submitted
      assert_nil client.fetch_acknowledgments.find { |ack| ack.claim_identifier == claim_id }
    end
  end

  def test_acknowledgment_table_with_integer_rejection_key_raises_at_construction
    body = [
      "    transaction_set: \"277CA\"\n",
      "    edits:\n",
      "      - code: \"SYN:INT-KEY\"\n",
      "        description: \"Synthetic rejection row keyed by an unquoted YAML number.\"\n"
    ]
    path = Tempfile.new([ "ack_table", ".yml" ])
    path.write(ACK_TABLE_HEADER.join)
    path.write("  12345:\n")
    body.each { |line| path.write(line) }
    path.close

    loaded = load_acknowledgment_table(path.path)
    assert_equal 12345, loaded.fetch("rejections").keys.first
    assert_equal(
      {
        "transaction_set" => "277CA",
        "edits" => [
          {
            "code" => "SYN:INT-KEY",
            "description" => "Synthetic rejection row keyed by an unquoted YAML number."
          }
        ]
      },
      loaded.fetch("rejections").fetch(12345)
    )

    error = assert_raises(ArgumentError) do
      Corvid::Rcm::FixtureClearinghouseClient.new(acknowledgment_table: path.path)
    end
    assert_equal INVALID_REJECTIONS_KEY_MESSAGE, error.message
    refute_includes error.message, "12345"
  ensure
    path&.unlink
  end

  def clock_a_forward_then_b_backward
    sequence = [
      Time.utc(2026, 9, 1, 12, 0, 0),
      Time.utc(2026, 9, 1, 12, 1, 0),
      Time.utc(2026, 9, 1, 11, 0, 0),
      Time.utc(2026, 9, 1, 11, 1, 0)
    ]
    index = 0
    lambda do
      reading = sequence.fetch(index)
      index += 1
      reading
    end
  end

  def test_fetch_acknowledgments_since_filters_by_received_at_not_submission_order
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: clock_a_forward_then_b_backward)

    client.submit_claim(Factory.claim(identifier: "CLM-R2-SINCE-A-739"))
    client.submit_claim(Factory.claim(identifier: "CLM-R2-SINCE-B-739"))

    filtered = client.fetch_acknowledgments(since: Time.utc(2026, 9, 1, 12, 0, 0))

    assert_equal 1, filtered.length
    assert_equal "CLM-R2-SINCE-A-739", filtered.fetch(0).claim_identifier
    assert_equal Time.utc(2026, 9, 1, 12, 1, 0), filtered.fetch(0).received_at
  end

  def test_submitted_mutation_does_not_clear_the_clients_submission_log
    client = client_with_advancing_clock

    client.submit_claim(Factory.claim(identifier: "CLM-R2-SUB-A-739"))
    client.submit_claim(Factory.claim(identifier: "CLM-R2-SUB-B-739"))

    returned = client.submitted
    begin
      returned.clear
    rescue FrozenError
      # A frozen copy must not mutate the client's log.
    end

    assert_equal 2, client.submitted.length
    assert_equal %w[CLM-R2-SUB-A-739 CLM-R2-SUB-B-739], client.submitted.map(&:identifier)
    refute_same returned, client.submitted
  end

  def test_duplicate_claim_submissions_get_distinct_later_trace_numbers
    client = client_with_advancing_clock
    claim_id = "CLM-R2-DUP-TRACE-739"

    client.submit_claim(Factory.claim(identifier: claim_id))
    client.submit_claim(Factory.claim(identifier: claim_id))

    traces = client.fetch_acknowledgments.map(&:trace_number)

    assert_equal 2, traces.length
    refute_equal traces.fetch(0), traces.fetch(1)
  end

  # -- #739 review round 3 (decided rules) -----------------------------------

  CANNED_RJ_0001_CODE = "A7:562"
  CANNED_RJ_0001_DESCRIPTION =
    "Entity's National Provider Identifier (NPI) — the billing provider NPI is not on file with this payer."
  CANNED_DELAYED_CODE = "SYN:277CA"
  CANNED_DELAYED_DESCRIPTION =
    "Payer-level claim acknowledgment — the claim was refused on a later 277CA after the clearinghouse accepted it."

  def assert_frozen_string_rejects_in_place_mutation(string)
    assert_raises(FrozenError) { string.clear }
    assert_raises(FrozenError) { string << "x" }
  end

  def test_immediate_canned_rejection_edit_strings_are_frozen_and_survive_resubmit
    client = client_with_advancing_clock

    ack = client.submit_claim(Factory.claim(identifier: "CLM-RJ-0001"))
    edit = ack.edits.first

    assert_equal CANNED_RJ_0001_CODE, edit.code
    assert_equal CANNED_RJ_0001_DESCRIPTION, edit.description
    assert_frozen_string_rejects_in_place_mutation(edit.code)
    assert_frozen_string_rejects_in_place_mutation(edit.description)

    second = client.submit_claim(Factory.claim(identifier: "CLM-RJ-0001"))
    second_edit = second.edits.first

    assert_equal CANNED_RJ_0001_CODE, second_edit.code
    assert_equal CANNED_RJ_0001_DESCRIPTION, second_edit.description
    refute_empty second_edit.code.strip
    refute_empty second_edit.description.strip
  end

  def test_fetched_delayed_rejection_edit_description_is_frozen_and_survives_resubmit
    client = client_with_advancing_clock

    client.submit_claim(Factory.claim(identifier: "CLM-RJ-DELAYED-0001"))
    ack = client.fetch_acknowledgments.fetch(0)
    edit = ack.edits.first

    assert_equal CANNED_DELAYED_CODE, edit.code
    assert_equal CANNED_DELAYED_DESCRIPTION, edit.description
    assert_frozen_string_rejects_in_place_mutation(edit.description)

    client.submit_claim(Factory.claim(identifier: "CLM-RJ-DELAYED-0001"))
    later = client.fetch_acknowledgments.fetch(1)
    second_edit = later.edits.first

    assert_equal CANNED_DELAYED_CODE, second_edit.code
    assert_equal CANNED_DELAYED_DESCRIPTION, second_edit.description
    refute_empty second_edit.code.strip
    refute_empty second_edit.description.strip
  end

  def test_quoted_string_false_delayed_rejection_is_rejected_at_submit_not_delayed
    claim_id = "CLM-R3-DELAYED-FALSE-STR-739"
    body = [
      "    delayed_rejection: \"false\"\n",
      "    transaction_set: \"277CA\"\n",
      "    edits:\n",
      "      - code: \"SYN:R3-FALSE-STR\"\n",
      "        description: \"Synthetic payer edit when delayed_rejection is the string false.\"\n",
      "        level: claim\n"
    ]
    expected_row = {
      "delayed_rejection" => "false",
      "transaction_set" => "277CA",
      "edits" => [
        {
          "code" => "SYN:R3-FALSE-STR",
          "description" => "Synthetic payer edit when delayed_rejection is the string false.",
          "level" => "claim"
        }
      ]
    }

    with_literal_acknowledgment_table(claim_id, body) do |loaded, _path, client|
      assert_equal expected_row, loaded.fetch("rejections").fetch(claim_id)

      immediate = client.submit_claim(Factory.claim(identifier: claim_id))

      assert immediate.rejected?
      refute immediate.accepted?
      edit = immediate.edits.first
      assert_equal "SYN:R3-FALSE-STR", edit.code
      assert_equal expected_row.fetch("edits").fetch(0).fetch("description"), edit.description
    end
  end

  def test_yes_string_delayed_rejection_is_rejected_at_submit_not_delayed
    claim_id = "CLM-R3-DELAYED-YES-STR-739"
    body = [
      "    delayed_rejection: \"yes\"\n",
      "    transaction_set: \"277CA\"\n",
      "    edits:\n",
      "      - code: \"SYN:R3-YES-STR\"\n",
      "        description: \"Synthetic payer edit when delayed_rejection is the string yes.\"\n",
      "        level: claim\n"
    ]
    expected_row = {
      "delayed_rejection" => "yes",
      "transaction_set" => "277CA",
      "edits" => [
        {
          "code" => "SYN:R3-YES-STR",
          "description" => "Synthetic payer edit when delayed_rejection is the string yes.",
          "level" => "claim"
        }
      ]
    }

    with_literal_acknowledgment_table(claim_id, body) do |loaded, _path, client|
      assert_equal expected_row, loaded.fetch("rejections").fetch(claim_id)

      immediate = client.submit_claim(Factory.claim(identifier: claim_id))

      assert immediate.rejected?
      refute immediate.accepted?
      edit = immediate.edits.first
      assert_equal "SYN:R3-YES-STR", edit.code
      assert_equal expected_row.fetch("edits").fetch(0).fetch("description"), edit.description
    end
  end

  # -- since: sub-second precision (#739) ------------------------------------
  #
  # Every reading falls inside the same whole second, 12:00:00. The client
  # reads the clock twice per submit, immediate then later, so the later
  # `received_at` values are the second reading of each pair. A filter that
  # compared whole seconds would see every reading as equal.

  SUB_SECOND_DELAYED_CLAIM_ID = "CLM-RJ-DELAYED-0001"
  SUB_SECOND_CLAIM_IDS = [ "CLM-SUBSEC-A-739", "CLM-SUBSEC-B-739", SUB_SECOND_DELAYED_CLAIM_ID ].freeze
  SUB_SECOND_IMMEDIATE_MILLISECONDS = [ 100, 300, 600 ].freeze
  SUB_SECOND_LATER_MILLISECONDS = [ 250, 500, 750 ].freeze
  ONE_NANOSECOND = Rational(1, 1_000_000_000)

  def sub_second_time(milliseconds)
    Time.utc(2026, 9, 1, 12, 0, Rational(milliseconds, 1000))
  end

  def sub_second_clock
    sequence = SUB_SECOND_IMMEDIATE_MILLISECONDS.zip(SUB_SECOND_LATER_MILLISECONDS).flatten.map do |milliseconds|
      sub_second_time(milliseconds)
    end
    index = 0
    lambda do
      reading = sequence.fetch(index)
      index += 1
      reading
    end
  end

  # Two clean claims, then the canned delayed rejection, all submitted and
  # acknowledged within one whole second.
  def client_with_sub_second_submissions
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: sub_second_clock)
    SUB_SECOND_CLAIM_IDS.each { |identifier| client.submit_claim(Factory.claim(identifier: identifier)) }
    client
  end

  def test_sub_second_later_acknowledgments_share_one_whole_second_and_keep_their_fractions
    all_later = client_with_sub_second_submissions.fetch_acknowledgments

    assert_equal SUB_SECOND_CLAIM_IDS, all_later.map(&:claim_identifier)
    assert_equal SUB_SECOND_LATER_MILLISECONDS.map { |ms| sub_second_time(ms) }, all_later.map(&:received_at)
    assert_equal [ Time.utc(2026, 9, 1, 12, 0, 0).to_i ], all_later.map { |later| later.received_at.to_i }.uniq
  end

  def test_fetch_acknowledgments_since_between_sub_second_received_ats_returns_only_the_later_ones
    client = client_with_sub_second_submissions
    all_later = client.fetch_acknowledgments

    after_b = client.fetch_acknowledgments(since: sub_second_time(625))

    assert_equal [ SUB_SECOND_DELAYED_CLAIM_ID ], after_b.map(&:claim_identifier)
    assert_equal [ sub_second_time(750) ], after_b.map(&:received_at)
    assert_equal all_later.drop(2), after_b

    after_a = client.fetch_acknowledgments(since: sub_second_time(400))

    assert_equal SUB_SECOND_CLAIM_IDS.drop(1), after_a.map(&:claim_identifier)
    assert_equal [ sub_second_time(500), sub_second_time(750) ], after_a.map(&:received_at)
    assert_equal all_later.drop(1), after_a
  end

  def test_sub_second_since_filter_keeps_the_delayed_rejection_and_it_is_never_accepted
    client = client_with_sub_second_submissions

    filtered = client.fetch_acknowledgments(since: sub_second_time(625))

    assert_equal 1, filtered.length
    delayed = filtered.fetch(0)
    assert_equal SUB_SECOND_DELAYED_CLAIM_ID, delayed.claim_identifier
    assert delayed.rejected?
    refute delayed.accepted?
    assert_equal :fix_and_resubmit, delayed.disposition
    refute_empty delayed.edits
    assert_operator delayed.received_at, :>=, sub_second_time(625)
    assert(filtered.all? { |later| later.received_at >= sub_second_time(625) })
  end

  def test_fetch_acknowledgments_since_equal_to_a_sub_second_received_at_is_inclusive
    client = client_with_sub_second_submissions
    all_later = client.fetch_acknowledgments

    from_b = client.fetch_acknowledgments(since: sub_second_time(500))

    assert_equal SUB_SECOND_CLAIM_IDS.drop(1), from_b.map(&:claim_identifier)
    assert_equal all_later.drop(1), from_b

    from_delayed = client.fetch_acknowledgments(since: all_later.last.received_at)

    assert_equal [ SUB_SECOND_DELAYED_CLAIM_ID ], from_delayed.map(&:claim_identifier)
    assert from_delayed.fetch(0).rejected?
    refute from_delayed.fetch(0).accepted?

    assert_equal all_later, client.fetch_acknowledgments(since: sub_second_time(250))
  end

  def test_fetch_acknowledgments_since_one_nanosecond_after_the_last_received_at_returns_empty
    client = client_with_sub_second_submissions
    last_received_at = client.fetch_acknowledgments.last.received_at
    just_after = last_received_at + ONE_NANOSECOND

    assert_equal last_received_at.to_i, just_after.to_i
    assert_operator just_after, :>, last_received_at
    assert_empty client.fetch_acknowledgments(since: just_after)
  end

  def test_fetch_acknowledgments_since_one_nanosecond_before_the_last_received_at_returns_only_it
    client = client_with_sub_second_submissions
    last_received_at = client.fetch_acknowledgments.last.received_at
    just_before = last_received_at - ONE_NANOSECOND

    assert_equal last_received_at.to_i, just_before.to_i
    assert_operator just_before, :<, last_received_at

    filtered = client.fetch_acknowledgments(since: just_before)

    assert_equal [ SUB_SECOND_DELAYED_CLAIM_ID ], filtered.map(&:claim_identifier)
    assert_equal [ last_received_at ], filtered.map(&:received_at)
    assert filtered.fetch(0).rejected?
    refute filtered.fetch(0).accepted?
  end

  # -- #739 review round 3 (unmatchable and hidden acknowledgments) ----------
  #
  # An acknowledgment that cannot be matched to a submission must never read
  # as accepted, and a later rejection must never be hidden from a poller
  # that asks `since:` the immediate acknowledgment.

  BLANK_CLAIM_IDENTIFIER_MESSAGE = "claim identifier must be a non-blank string"
  CLOCK_WENT_BACKWARDS_MESSAGE = "clock went backwards between acknowledgments"
  BLANK_CLAIM_IDENTIFIERS = [ nil, "", "   ", "\t\n" ].freeze
  NON_STRING_CLAIM_IDENTIFIERS = [ 739, :"CLM-SYMBOL-739" ].freeze

  # Counts its own readings, so a test can tell whether submit read it.
  def counting_clock
    readings = 0
    clock = lambda do
      readings += 1
      Time.utc(2026, 9, 1, 12, 0, 0) + (readings * 60)
    end
    [ clock, -> { readings } ]
  end

  # Returns the given readings in order, then fails on any further read.
  def sequence_clock(*readings)
    index = 0
    lambda do
      reading = readings.fetch(index)
      index += 1
      reading
    end
  end

  def assert_submit_refuses_identifier(identifier)
    clock, readings = counting_clock
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: clock)

    error = assert_raises(ArgumentError, "identifier #{identifier.inspect} must be refused") do
      client.submit_claim(Factory.claim(identifier: identifier))
    end
    assert_equal BLANK_CLAIM_IDENTIFIER_MESSAGE, error.message
    assert_empty client.submitted
    assert_empty client.fetch_acknowledgments
    assert_equal 0, readings.call, "a refused identifier must not read the clock"
  end

  def test_submit_claim_with_a_nil_or_blank_identifier_raises_with_fixed_message_and_records_nothing
    BLANK_CLAIM_IDENTIFIERS.each { |identifier| assert_submit_refuses_identifier(identifier) }
  end

  def test_submit_claim_with_a_non_string_identifier_raises_with_fixed_message_and_records_nothing
    NON_STRING_CLAIM_IDENTIFIERS.each { |identifier| assert_submit_refuses_identifier(identifier) }
  end

  def test_a_refused_blank_identifier_leaves_the_client_usable_and_the_trace_counter_untouched
    client = client_with_advancing_clock

    assert_raises(ArgumentError) { client.submit_claim(Factory.claim(identifier: "  ")) }
    client.submit_claim(Factory.claim(identifier: "CLM-R3-AFTER-BLANK-739"))

    later = client.fetch_acknowledgments

    assert_equal [ "CLM-R3-AFTER-BLANK-739" ], client.submitted.map(&:identifier)
    assert_equal [ "ACK-CLM-R3-AFTER-BLANK-739-LATER-1" ], later.map(&:trace_number)
  end

  def test_clock_going_backwards_between_acknowledgments_raises_with_fixed_message_and_records_nothing
    first = Time.utc(2026, 9, 1, 12, 0, 0)

    [ 60, ONE_NANOSECOND ].each do |step_back|
      client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: sequence_clock(first, first - step_back))

      error = assert_raises(ArgumentError, "a second reading #{step_back}s earlier must be refused") do
        client.submit_claim(Factory.claim(identifier: "CLM-R3-BACKWARDS-739"))
      end
      assert_equal CLOCK_WENT_BACKWARDS_MESSAGE, error.message
      assert_empty client.submitted
      assert_empty client.fetch_acknowledgments
      assert_empty client.fetch_acknowledgments(since: first)
    end
  end

  # The fail-open this closes: the claim is accepted at the front door, the
  # payer refuses it later, and a backwards second reading stamps that
  # rejection before the immediate acknowledgment. A poller asking `since:`
  # the immediate `received_at` would then never see the rejection.
  def test_a_backwards_clock_cannot_hide_the_delayed_rejection_from_a_since_poller
    first = Time.utc(2026, 9, 1, 12, 0, 0)
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: sequence_clock(first, first - 1))

    error = assert_raises(ArgumentError) do
      client.submit_claim(Factory.claim(identifier: SUB_SECOND_DELAYED_CLAIM_ID))
    end
    assert_equal CLOCK_WENT_BACKWARDS_MESSAGE, error.message
    refute_includes error.message, SUB_SECOND_DELAYED_CLAIM_ID
    assert_empty client.submitted
    assert_empty client.fetch_acknowledgments
    assert_empty client.fetch_acknowledgments(since: first)
  end

  def test_a_backwards_clock_submit_leaves_the_client_usable_and_the_trace_counter_untouched
    first = Time.utc(2026, 9, 1, 12, 0, 0)
    client = Corvid::Rcm::FixtureClearinghouseClient.new(
      clock: sequence_clock(first, first - 60, first + 60, first + 120)
    )

    assert_raises(ArgumentError) { client.submit_claim(Factory.claim(identifier: SUB_SECOND_DELAYED_CLAIM_ID)) }
    immediate = client.submit_claim(Factory.claim(identifier: SUB_SECOND_DELAYED_CLAIM_ID))

    later = client.fetch_acknowledgments(since: immediate.received_at)

    assert immediate.accepted?
    assert_equal [ "ACK-#{SUB_SECOND_DELAYED_CLAIM_ID}-LATER-1" ], later.map(&:trace_number)
    assert later.fetch(0).rejected?
    refute later.fetch(0).accepted?
    assert_equal 1, client.submitted.length
  end

  # Guard for the boundary: equal readings are not "backwards".
  def test_an_equal_second_clock_reading_is_allowed_and_returned_by_since_the_immediate_received_at
    reading = Time.utc(2026, 9, 1, 12, 0, 0)
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: sequence_clock(reading, reading))

    immediate = client.submit_claim(Factory.claim(identifier: SUB_SECOND_DELAYED_CLAIM_ID))
    later = client.fetch_acknowledgments(since: immediate.received_at)

    assert immediate.accepted?
    assert_equal reading, immediate.received_at
    assert_equal [ SUB_SECOND_DELAYED_CLAIM_ID ], later.map(&:claim_identifier)
    assert_equal immediate.received_at, later.fetch(0).received_at
    assert later.fetch(0).rejected?
    refute later.fetch(0).accepted?
  end

  # -- #739 review round 4 (identity strings are owned, frozen copies) -------
  #
  # An acknowledgment says which claim it is about. If it shares the caller's
  # String, or hands out a mutable one, a later rejection can be re-attributed
  # to another claim after the fact. Every identifier here starts as a mutable
  # String (`+"..."`), because a frozen literal would hide the defect.

  IDENTITY_DELAYED_CLAIM_ID = "CLM-RJ-DELAYED-0001"
  IDENTITY_ACCEPTED_CLAIM_ID = "CLM-IDENTITY-ACCEPTED-0739"
  IDENTITY_FRONT_DOOR_CLAIM_ID = "CLM-IDENTITY-FRONTDOOR-0739"
  IDENTITY_OTHER_CLAIM_ID = "CLM-OTHER-9999"

  # Each in-place mutation a caller could apply to its own identifier String.
  CALLER_IDENTIFIER_MUTATIONS = {
    replace: ->(string) { string.replace(IDENTITY_OTHER_CLAIM_ID) },
    append: ->(string) { string << "-TAMPERED" },
    clear: ->(string) { string.clear }
  }.freeze

  # Submits one claim under a mutable copy of `original`. Returns the client,
  # the caller's own String, and the immediate acknowledgment.
  def submit_with_mutable_identifier(original, **claim_overrides)
    client = client_with_advancing_clock
    caller_identifier = +original
    immediate = client.submit_claim(Factory.claim(identifier: caller_identifier, **claim_overrides))
    [ client, caller_identifier, immediate ]
  end

  def assert_identity_string_refuses_in_place_mutation(string, label)
    assert_raises(FrozenError, "#{label} must refuse clear") { string.clear }
    assert_raises(FrozenError, "#{label} must refuse replace") { string.replace(IDENTITY_OTHER_CLAIM_ID) }
    assert_raises(FrozenError, "#{label} must refuse <<") { string << "-TAMPERED" }
  end

  # Runs the block once per caller mutation, each against a fresh client. The
  # block gets the mutation name, the immediate acknowledgment, and the first
  # later acknowledgment fetched after the caller's String was mutated.
  def each_caller_identifier_mutation(original, **claim_overrides)
    CALLER_IDENTIFIER_MUTATIONS.each do |name, mutate|
      client, caller_identifier, immediate = submit_with_mutable_identifier(original, **claim_overrides)
      mutate.call(caller_identifier)
      refute_equal original, caller_identifier, "guard: #{name} must have changed the caller's String"

      yield name, immediate, client.fetch_acknowledgments.fetch(0)
    end
  end

  def assert_acknowledgments_still_name(original, name, immediate, later)
    assert_equal original, immediate.claim_identifier,
      "immediate claim_identifier followed the caller's #{name}"
    assert_equal "ACK-#{original}", immediate.trace_number,
      "immediate trace_number followed the caller's #{name}"
    assert_equal original, later.claim_identifier,
      "later claim_identifier followed the caller's #{name}"
    assert_equal "ACK-#{original}-LATER-1", later.trace_number,
      "later trace_number followed the caller's #{name}"
  end

  def test_mutating_the_callers_identifier_after_submit_does_not_reattribute_a_delayed_rejection
    each_caller_identifier_mutation(IDENTITY_DELAYED_CLAIM_ID) do |name, immediate, later|
      assert_acknowledgments_still_name(IDENTITY_DELAYED_CLAIM_ID, name, immediate, later)
      assert immediate.accepted?
      assert later.rejected?, "the delayed rejection must still read rejected after #{name}"
      refute later.accepted?
      assert_equal [ CANNED_DELAYED_CODE ], later.edits.map(&:code)
    end
  end

  def test_mutating_the_callers_identifier_after_submit_does_not_change_an_accepted_claims_acknowledgments
    each_caller_identifier_mutation(IDENTITY_ACCEPTED_CLAIM_ID) do |name, immediate, later|
      assert_acknowledgments_still_name(IDENTITY_ACCEPTED_CLAIM_ID, name, immediate, later)
      assert immediate.accepted?
      assert later.accepted?
    end
  end

  def test_mutating_the_callers_identifier_after_submit_does_not_change_a_front_door_rejections_acknowledgments
    each_caller_identifier_mutation(IDENTITY_FRONT_DOOR_CLAIM_ID, billing_provider_npi: nil) do |name, immediate, later|
      assert_acknowledgments_still_name(IDENTITY_FRONT_DOOR_CLAIM_ID, name, immediate, later)
      assert immediate.rejected?
      assert later.rejected?, "the front-door rejection must still read rejected after #{name}"
      refute later.accepted?
    end
  end

  def test_acknowledgment_claim_identifiers_are_not_the_callers_string_object
    client, caller_identifier, immediate = submit_with_mutable_identifier(IDENTITY_DELAYED_CLAIM_ID)
    later = client.fetch_acknowledgments.fetch(0)

    refute_same caller_identifier, immediate.claim_identifier,
      "the immediate acknowledgment holds the caller's own String"
    refute_same caller_identifier, later.claim_identifier,
      "the later acknowledgment holds the caller's own String"
    assert_equal IDENTITY_DELAYED_CLAIM_ID, immediate.claim_identifier
    assert_equal IDENTITY_DELAYED_CLAIM_ID, later.claim_identifier
  end

  def test_immediate_acknowledgment_identity_strings_are_frozen
    {
      IDENTITY_DELAYED_CLAIM_ID => {},
      IDENTITY_ACCEPTED_CLAIM_ID => {},
      IDENTITY_FRONT_DOOR_CLAIM_ID => { billing_provider_npi: nil }
    }.each do |original, overrides|
      _client, _caller_identifier, immediate = submit_with_mutable_identifier(original, **overrides)

      assert_identity_string_refuses_in_place_mutation(immediate.claim_identifier, "immediate claim_identifier")
      assert_identity_string_refuses_in_place_mutation(immediate.trace_number, "immediate trace_number")
      assert_predicate immediate.transaction_set, :frozen?
      assert_equal original, immediate.claim_identifier
      assert_equal "ACK-#{original}", immediate.trace_number
    end
  end

  def test_fetched_later_acknowledgment_claim_identifier_is_frozen_and_a_second_fetch_is_unchanged
    {
      IDENTITY_DELAYED_CLAIM_ID => {},
      IDENTITY_ACCEPTED_CLAIM_ID => {},
      IDENTITY_FRONT_DOOR_CLAIM_ID => { billing_provider_npi: nil }
    }.each do |original, overrides|
      client, _caller_identifier, _immediate = submit_with_mutable_identifier(original, **overrides)

      fetched = client.fetch_acknowledgments.fetch(0)
      assert_identity_string_refuses_in_place_mutation(fetched.claim_identifier, "later claim_identifier")
      assert_predicate fetched.transaction_set, :frozen?

      assert_equal original, client.fetch_acknowledgments.fetch(0).claim_identifier
    end
  end

  def test_fetched_later_acknowledgment_trace_number_is_frozen_and_a_second_fetch_is_unchanged
    {
      IDENTITY_DELAYED_CLAIM_ID => {},
      IDENTITY_ACCEPTED_CLAIM_ID => {},
      IDENTITY_FRONT_DOOR_CLAIM_ID => { billing_provider_npi: nil }
    }.each do |original, overrides|
      client, _caller_identifier, _immediate = submit_with_mutable_identifier(original, **overrides)

      fetched = client.fetch_acknowledgments.fetch(0)
      assert_identity_string_refuses_in_place_mutation(fetched.trace_number, "later trace_number")

      assert_equal "ACK-#{original}-LATER-1", client.fetch_acknowledgments.fetch(0).trace_number
    end
  end

  # The repro from the review, end to end: whatever a caller does to the
  # acknowledgment it was handed, the next fetch still reports a rejection
  # of the original claim.
  def test_a_fetched_delayed_rejection_cannot_be_reattributed_through_its_own_strings
    client, _caller_identifier, _immediate = submit_with_mutable_identifier(IDENTITY_DELAYED_CLAIM_ID)

    fetched = client.fetch_acknowledgments.fetch(0)
    begin
      fetched.claim_identifier.replace(IDENTITY_OTHER_CLAIM_ID)
    rescue FrozenError
      nil
    end
    begin
      fetched.trace_number.clear
    rescue FrozenError
      nil
    end

    again = client.fetch_acknowledgments.fetch(0)
    assert_equal IDENTITY_DELAYED_CLAIM_ID, again.claim_identifier
    assert_equal "ACK-#{IDENTITY_DELAYED_CLAIM_ID}-LATER-1", again.trace_number
    assert again.rejected?
    refute again.accepted?
  end

  # -- #739 review round 5 (received_at and a single identifier read) --------
  #
  # Two ways a recorded acknowledgment could still be changed or mis-built.
  # A Time is mutable in place (`localtime` rewrites its offset, and with it
  # the calendar date it reports), so `received_at` must be a frozen copy
  # that is neither the clock's object nor shared between fetches. And the
  # claim's identifier must be read once per submit: the reading that was
  # checked is the reading that is used.

  RECEIVED_AT_LATE_EVENING = Time.utc(2026, 9, 1, 23, 30).freeze
  RECEIVED_AT_DATE = Date.new(2026, 9, 1)
  RECEIVED_AT_OTHER_OFFSET = "+09:00"
  SINGLE_READ_REJECTED_CLAIM_ID = "CLM-RJ-0001"

  # A claim-shaped stand-in. Everything but `identifier` is delegated to a
  # synthetic factory claim; `identifier` hands out the given readings in
  # order (the last one repeats) and counts how often it was asked.
  class CountingIdentifierClaim
    attr_reader :identifier_reads

    def initialize(readings, claim: Factory.claim)
      @readings = readings
      @claim = claim
      @identifier_reads = 0
    end

    def identifier
      reading = @readings.fetch(@identifier_reads) { @readings.last }
      @identifier_reads += 1
      reading
    end

    def respond_to_missing?(name, include_private = false)
      @claim.respond_to?(name, include_private) || super
    end

    def method_missing(name, ...)
      return super unless @claim.respond_to?(name)

      @claim.public_send(name, ...)
    end
  end

  def late_evening_client
    Corvid::Rcm::FixtureClearinghouseClient.new(clock: -> { Time.utc(2026, 9, 1, 23, 30) })
  end

  def test_a_fetched_later_acknowledgment_received_at_cannot_be_moved_to_another_offset
    client = late_evening_client
    client.submit_claim(Factory.claim(identifier: IDENTITY_DELAYED_CLAIM_ID))

    assert_raises(FrozenError, "the later received_at must refuse localtime") do
      client.fetch_acknowledgments.fetch(0).received_at.localtime(RECEIVED_AT_OTHER_OFFSET)
    end

    again = client.fetch_acknowledgments.fetch(0)
    assert_equal 0, again.received_at.utc_offset
    assert_equal RECEIVED_AT_DATE, again.received_at.to_date
    assert_equal RECEIVED_AT_LATE_EVENING, again.received_at
  end

  def test_a_fetched_later_acknowledgment_received_at_is_frozen
    client = late_evening_client
    client.submit_claim(Factory.claim(identifier: IDENTITY_DELAYED_CLAIM_ID))

    assert_predicate client.fetch_acknowledgments.fetch(0).received_at, :frozen?
  end

  def test_the_immediate_acknowledgment_received_at_cannot_be_moved_to_another_offset
    immediate = late_evening_client.submit_claim(Factory.claim(identifier: IDENTITY_DELAYED_CLAIM_ID))

    assert_predicate immediate.received_at, :frozen?
    assert_raises(FrozenError, "the immediate received_at must refuse localtime") do
      immediate.received_at.localtime(RECEIVED_AT_OTHER_OFFSET)
    end
    assert_equal 0, immediate.received_at.utc_offset
    assert_equal RECEIVED_AT_DATE, immediate.received_at.to_date
  end

  def test_a_clock_that_returns_the_same_time_object_does_not_share_it_with_acknowledgments
    shared = Time.utc(2026, 9, 1, 23, 30)
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: -> { shared })
    immediate = client.submit_claim(Factory.claim(identifier: IDENTITY_DELAYED_CLAIM_ID))

    shared.localtime(RECEIVED_AT_OTHER_OFFSET)

    later = client.fetch_acknowledgments.fetch(0)
    refute_same shared, immediate.received_at, "the immediate acknowledgment holds the clock's own Time"
    refute_same shared, later.received_at, "the later acknowledgment holds the clock's own Time"
    assert_equal 0, immediate.received_at.utc_offset, "the immediate received_at followed the clock's Time"
    assert_equal 0, later.received_at.utc_offset, "the later received_at followed the clock's Time"
    assert_equal RECEIVED_AT_DATE, immediate.received_at.to_date
    assert_equal RECEIVED_AT_DATE, later.received_at.to_date
  end

  def test_a_clock_time_object_is_not_frozen_by_the_client
    shared = Time.utc(2026, 9, 1, 23, 30)
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: -> { shared })
    client.submit_claim(Factory.claim(identifier: IDENTITY_DELAYED_CLAIM_ID))

    refute_predicate shared, :frozen?, "the clock's own Time was frozen in place"
  end

  def test_submit_claim_reads_the_identifier_exactly_once
    claim = CountingIdentifierClaim.new([ SINGLE_READ_REJECTED_CLAIM_ID ])

    client_with_advancing_clock.submit_claim(claim)

    assert_equal 1, claim.identifier_reads, "submit_claim must read claim.identifier once"
  end

  # The reviewer's repro: a listed rejection on the first reading and nil on
  # every reading after it. The first reading is the one that was checked, so
  # it is the one that decides the outcome. Never accepted, never nil.
  def test_an_identifier_that_changes_after_the_first_read_is_still_rejected_as_first_read
    client = client_with_advancing_clock
    claim = CountingIdentifierClaim.new([ SINGLE_READ_REJECTED_CLAIM_ID, nil ])

    immediate = client.submit_claim(claim)
    later = client.fetch_acknowledgments.fetch(0)

    assert_equal SINGLE_READ_REJECTED_CLAIM_ID, immediate.claim_identifier
    assert immediate.rejected?, "a listed rejection was accepted at the front door"
    refute immediate.accepted?
    assert_equal SINGLE_READ_REJECTED_CLAIM_ID, later.claim_identifier
    assert later.rejected?, "a listed rejection was accepted on the later acknowledgment"
    refute later.accepted?
    assert_equal "ACK-#{SINGLE_READ_REJECTED_CLAIM_ID}", immediate.trace_number
    assert_equal "ACK-#{SINGLE_READ_REJECTED_CLAIM_ID}-LATER-1", later.trace_number
    assert_equal 1, claim.identifier_reads
  end

  def test_an_identifier_that_reads_as_another_listed_claim_after_the_first_read_does_not_switch
    client = client_with_advancing_clock
    claim = CountingIdentifierClaim.new([ SINGLE_READ_REJECTED_CLAIM_ID, IDENTITY_ACCEPTED_CLAIM_ID ])

    immediate = client.submit_claim(claim)
    later = client.fetch_acknowledgments.fetch(0)

    assert_equal SINGLE_READ_REJECTED_CLAIM_ID, immediate.claim_identifier
    assert immediate.rejected?
    assert_equal SINGLE_READ_REJECTED_CLAIM_ID, later.claim_identifier
    assert later.rejected?
  end

  # The other order: the first reading is the unusable one. A usable second
  # reading must not rescue it; the submit raises and records nothing.
  def test_an_identifier_that_is_blank_on_the_first_read_is_refused_and_records_nothing
    [ nil, "   " ].each do |first_reading|
      client = client_with_advancing_clock
      claim = CountingIdentifierClaim.new([ first_reading, SINGLE_READ_REJECTED_CLAIM_ID ])

      error = assert_raises(ArgumentError) { client.submit_claim(claim) }

      assert_equal BLANK_CLAIM_IDENTIFIER_MESSAGE, error.message
      assert_equal 1, claim.identifier_reads, "a refused submit must still read claim.identifier once"
      assert_empty client.submitted
      assert_empty client.fetch_acknowledgments
    end
  end

  # Regression guard for the in-submit snapshot: the clock runs inside
  # `submit_claim`, after the identifier was copied, so a clock that rewrites
  # the caller's String mid-submit must not reach the later acknowledgment.
  def test_a_clock_that_mutates_the_callers_identifier_mid_submit_does_not_change_the_later_acknowledgment
    caller_identifier = +IDENTITY_DELAYED_CLAIM_ID
    readings = 0
    clock = lambda do
      readings += 1
      caller_identifier.replace(IDENTITY_OTHER_CLAIM_ID) if readings == 1
      Time.utc(2026, 9, 1, 12, 0, readings)
    end
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: clock)

    immediate = client.submit_claim(Factory.claim(identifier: caller_identifier))
    later = client.fetch_acknowledgments.fetch(0)

    assert_equal IDENTITY_OTHER_CLAIM_ID, caller_identifier, "the clock did not mutate the caller's String"
    assert_equal IDENTITY_DELAYED_CLAIM_ID, immediate.claim_identifier
    assert immediate.accepted?
    assert_equal IDENTITY_DELAYED_CLAIM_ID, later.claim_identifier
    assert_equal "ACK-#{IDENTITY_DELAYED_CLAIM_ID}-LATER-1", later.trace_number
    assert later.rejected?
    refute later.accepted?
    assert_equal [ CANNED_DELAYED_CODE ], later.edits.map(&:code)
  end
end
