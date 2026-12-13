# frozen_string_literal: true

require "minitest/autorun"
require "securerandom"
require "fileutils"
require "tempfile"
require "bigdecimal"
require "date"
require "yaml"

require "corvid"
require "corvid/rcm"
require_relative "claim_factory"

class Corvid::Rcm::FixtureClearinghouseClientTest < Minitest::Test
  Factory = Corvid::Rcm::ClaimFactory
  FIXED_CLOCK = -> { Time.utc(2026, 9, 1, 12, 0, 0) }

  # -- the interface ---------------------------------------------------------

  def test_it_implements_the_clearinghouse_client_interface
    assert_kind_of Corvid::Rcm::ClearinghouseClient, @client
  end

  def test_the_interface_itself_refuses_to_pretend_it_works
    bare = Corvid::Rcm::ClearinghouseClient.new

    assert_raises(NotImplementedError) { bare.submit_claim(Factory.claim) }
    assert_raises(NotImplementedError) { bare.fetch_remittances }
    assert_raises(NotImplementedError) { bare.check_claim_status("CLM-1") }
  end

  # -- claim status (277 STC, typed) -----------------------------------------

  INVALID_CLAIM_IDENTIFIER_MESSAGE = "claim_identifier must be a non-blank String"
  UNKNOWN_FIELD_MESSAGE = "canned claim status row has an unknown field"
  CATEGORY_CODE_STRING_MESSAGE = "category_code must be a String"
  PAID_AMOUNT_STRING_MESSAGE = "paid_amount must be a decimal string"
  INVALID_CALENDAR_DATE_MESSAGE = "paid_date is not a valid calendar date"

  def setup
    @tmpdir = Dir.mktmpdir("corvid-fixture-claim-status-")
    @client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: FIXED_CLOCK)
  end

  def teardown
    FileUtils.remove_entry(@tmpdir) if @tmpdir
  end

  def test_a_pending_claim_status_from_the_fixture_table
    status = @client.check_claim_status("CLM-ST-PENDING")

    assert_equal "CLM-ST-PENDING", status.claim_identifier
    assert_equal :pending, status.category
    assert_equal "P1", status.category_code
    refute_empty status.status_code.to_s.strip
    assert_nil status.paid_amount
    assert_nil status.raw_reference
    assert_equal FIXED_CLOCK.call, status.as_of
    assert status.pending?
    refute status.final?
  end

  def test_a_paid_claim_status_carries_exact_money_and_dates
    status = @client.check_claim_status("CLM-ST-PAID")

    assert_equal :finalized_paid, status.category
    assert_equal "F1", status.category_code
    assert_equal BigDecimal("125.40"), status.paid_amount
    assert_kind_of Date, status.paid_date
    refute_empty status.payer_control_number.to_s.strip
    refute_empty status.status_code.to_s.strip
    assert status.paid?
    assert status.final?
    refute status.denied?
    refute status.rejected?
  end

  def test_a_denied_claim_status_is_adjudicated_not_rejected
    status = @client.check_claim_status("CLM-ST-DENIED")

    assert_equal :finalized_denied, status.category
    assert_equal "F2", status.category_code
    assert_nil status.paid_amount
    refute_empty status.status_code.to_s.strip
    assert status.denied?
    refute status.rejected?, "adjudicated denial must stay separate from front-end rejection"
    assert status.final?
  end

  def test_a_rejected_claim_status_is_front_end_not_denied
    status = @client.check_claim_status("CLM-ST-REJECTED")

    assert_equal :rejected, status.category
    assert_equal "A7", status.category_code
    refute_empty status.status_code.to_s.strip
    assert status.rejected?
    refute status.denied?
    refute status.final?
  end

  # Amended (#740 rule 6): :not_found is an explicit canned answer
  # (CLM-ST-UNKNOWN), not what a missing row reads as.
  def test_the_canned_unknown_claim_is_not_found_with_no_codes
    status = @client.check_claim_status("CLM-ST-UNKNOWN")

    assert_equal :not_found, status.category
    assert_equal "CLM-ST-UNKNOWN", status.claim_identifier
    assert_nil status.category_code
    assert_nil status.status_code
    assert_nil status.paid_amount
    assert_nil status.paid_date
    assert_nil status.raw_reference
    assert_equal FIXED_CLOCK.call, status.as_of
    refute status.paid?
    refute status.denied?
    refute status.rejected?
    refute status.final?
  end

  # Amended (#740 rule 6): absence of a row is not verification of anything.
  # The fixture could not determine, so it must not say "the payer has no
  # such claim" and must never say paid or denied.
  def test_a_claim_identifier_with_no_row_is_undetermined_not_not_found
    status = @client.check_claim_status("CLM-ST-NO-ROW-0001")

    assert_equal :undetermined, status.category
    refute_equal :not_found, status.category
    assert_equal "CLM-ST-NO-ROW-0001", status.claim_identifier
    assert_nil status.category_code
    assert_nil status.status_code
    assert_nil status.paid_amount
    assert_nil status.paid_date
    assert_equal FIXED_CLOCK.call, status.as_of
    refute status.paid?
    refute status.denied?
    refute status.rejected?
    refute status.pending?
    refute status.final?
  end

  def test_the_canned_rows_carry_the_agreed_stc_codes
    expected = {
      "CLM-ST-PENDING" => [ :pending, "P1", "45" ],
      "CLM-ST-PAID" => [ :finalized_paid, "F1", "65" ],
      "CLM-ST-DENIED" => [ :finalized_denied, "F2", "585" ],
      "CLM-ST-REJECTED" => [ :rejected, "A7", "21" ]
    }

    expected.each do |identifier, (category, category_code, status_code)|
      status = @client.check_claim_status(identifier)

      assert_equal identifier, status.claim_identifier
      assert_equal category, status.category, identifier
      assert_equal category_code, status.category_code, identifier
      assert_equal status_code, status.status_code, identifier
      assert_equal category,
                   Corvid::Rcm::ClaimStatus.category_for(status.category_code, status.status_code),
                   "#{identifier} must agree with the mapping of its own codes"
    end
  end

  def test_the_canned_paid_amount_is_an_exact_bigdecimal_and_never_a_float
    status = @client.check_claim_status("CLM-ST-PAID")

    assert_instance_of BigDecimal, status.paid_amount
    assert_equal BigDecimal("125.40"), status.paid_amount
    assert_equal Date.new(2026, 8, 15), status.paid_date
  end

  def test_only_the_canned_paid_claim_carries_payment_fields
    %w[CLM-ST-PENDING CLM-ST-DENIED CLM-ST-REJECTED CLM-ST-UNKNOWN CLM-ST-NO-ROW-0001].each do |identifier|
      status = @client.check_claim_status(identifier)

      assert_nil status.paid_amount, identifier
      assert_nil status.paid_date, identifier
      refute status.paid?, identifier
    end
  end

  def test_canned_rejected_and_denied_stay_distinct_categories
    rejected = @client.check_claim_status("CLM-ST-REJECTED")
    denied = @client.check_claim_status("CLM-ST-DENIED")

    assert rejected.rejected?
    refute rejected.denied?
    assert denied.denied?
    refute denied.rejected?
    refute_equal rejected.category, denied.category
  end

  def test_the_shipped_claim_status_table_has_an_explicit_not_found_row_with_no_codes
    path = File.expand_path("../../../lib/corvid/rcm/data/clearinghouse_claim_statuses.yml", __dir__)

    assert File.file?(path), "expected clearinghouse_claim_statuses.yml beside other RCM data tables"

    table = YAML.safe_load_file(path, permitted_classes: [ Date ])

    assert_equal %w[CLM-ST-DENIED CLM-ST-PAID CLM-ST-PENDING CLM-ST-REJECTED CLM-ST-UNKNOWN],
                 table.keys.sort
    unknown = table.fetch("CLM-ST-UNKNOWN")

    assert_equal "not_found", unknown["category"]
    assert_nil unknown["category_code"]
    assert_nil unknown["status_code"]
    assert_equal [ "CLM-ST-UNKNOWN" ],
                 table.select { |_identifier, row| row["category"] == "not_found" }.keys
  end

  # -- #740 rule 5: Unicode-blank identifiers --------------------------------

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

  UNICODE_BLANK_CLAIM_IDENTIFIERS.each do |label, blank|
    define_method("test_check_claim_status_refuses_an_identifier_made_only_of_#{label}") do
      error = assert_raises(ArgumentError) { @client.check_claim_status(blank) }

      assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
      refute_includes error.message, blank unless blank.delete(" ").empty?
    end
  end

  [ nil, 123, :sym ].each do |bad|
    define_method("test_check_claim_status_refuses_a_#{bad.class.name.downcase}_identifier") do
      error = assert_raises(ArgumentError) { @client.check_claim_status(bad) }

      assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
      refute_includes error.message, bad.to_s unless bad.nil?
    end
  end

  def test_check_claim_status_accepts_an_identifier_with_real_characters
    status = @client.check_claim_status("CLM-ST-PAID")

    assert_equal "CLM-ST-PAID", status.claim_identifier
    assert_equal :finalized_paid, status.category
  end

  # -- review round 2 (#740): exact claim identifier lookup ------------------

  # Amended (#740 rule 6): a near-miss identifier has no row, so it reads
  # :undetermined (was :not_found), and still never borrows the paid row.
  EXACT_LOOKUP_NO_ROW_IDENTIFIERS = [
    " CLM-ST-PAID",
    "CLM-ST-PAID ",
    "clm-st-paid",
    "CLM-ST-PAID\u200B",
    "CLM-ST-UNKNOWN "
  ].freeze

  EXACT_LOOKUP_NO_ROW_IDENTIFIERS.each do |identifier|
    label = identifier.gsub("\u200B", "ZWSP").gsub(/\W/, "_")

    define_method("test_check_claim_status_treats_#{label}_as_undetermined") do
      status = @client.check_claim_status(identifier)

      assert_equal :undetermined, status.category
      assert_equal identifier, status.claim_identifier
      assert_nil status.category_code
      assert_nil status.paid_amount
    end
  end

  def test_check_claim_status_rejects_blank_or_non_string_identifiers
    [ nil, "", "   ", 12_345 ].each do |bad|
      error = assert_raises(ArgumentError) { @client.check_claim_status(bad) }

      assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
    end
  end

  # -- review round 1 (#740): canned claim-status table validation -----------

  def test_fixture_loader_refuses_a_yaml_float_paid_amount
    expected_row = {
      "category" => "finalized_paid",
      "category_code" => "F1",
      "status_code" => "65",
      "paid_amount" => 12_345_678_901_234_567.89,
      "paid_date" => nil
    }
    path = write_claim_status_table(<<~YAML, "SYN-740-FLOAT" => expected_row)
      SYN-740-FLOAT:
        category: finalized_paid
        category_code: "F1"
        status_code: "65"
        paid_amount: 12345678901234567.89
        paid_date: null
    YAML

    assert_fixture_load_refusal(PAID_AMOUNT_STRING_MESSAGE, path, "SYN-740-FLOAT")
  end

  def test_fixture_loader_refuses_category_disagreeing_with_category_code
    expected_row = {
      "category" => "finalized_paid",
      "category_code" => "F2",
      "status_code" => "65",
      "paid_amount" => "10.00",
      "paid_date" => nil
    }
    path = write_claim_status_table(<<~YAML, "SYN-740-MISMATCH" => expected_row)
      SYN-740-MISMATCH:
        category: finalized_paid
        category_code: "F2"
        status_code: "65"
        paid_amount: "10.00"
        paid_date: null
    YAML

    assert_fixture_load_refusal(category_disagrees_message, path, "SYN-740-MISMATCH")
  end

  # #740 rule 3 at the loader: a row whose category disagrees with the pair
  # of codes (paid category, denied-charge status) is refused at construction.
  def test_fixture_loader_refuses_a_paid_row_whose_status_code_conflicts
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-CONFLICT:
        category: finalized_paid
        category_code: "F1"
        status_code: "585"
        paid_amount: "10.00"
        paid_date: null
    YAML
      assert_fixture_load_refusal(category_disagrees_message, path, "SYN-740-CONFLICT")
    end
  end

  def test_fixture_loader_refuses_a_denied_row_whose_status_code_conflicts
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-CONFLICT-DENIED:
        category: finalized_denied
        category_code: "F2"
        status_code: "65"
        paid_amount: null
        paid_date: null
    YAML
      assert_fixture_load_refusal(category_disagrees_message, path, "SYN-740-CONFLICT-DENIED")
    end
  end

  def test_fixture_loader_refuses_a_not_found_row_that_names_a4
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-NOT-FOUND-A4:
        category: not_found
        category_code: "A4"
        status_code: null
        paid_amount: null
        paid_date: null
    YAML
      assert_fixture_load_refusal(category_disagrees_message, path, "SYN-740-NOT-FOUND-A4")
    end
  end

  def test_fixture_loader_accepts_conflicting_codes_recorded_as_undetermined
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-CONFLICT-OK:
        category: undetermined
        category_code: "F1"
        status_code: "585"
        paid_amount: null
        paid_date: null
    YAML
      client = Corvid::Rcm::FixtureClearinghouseClient.new(claim_statuses: path, clock: FIXED_CLOCK)
      status = client.check_claim_status("SYN-740-CONFLICT-OK")

      assert_equal :undetermined, status.category
      assert_equal "F1", status.category_code
      assert_equal "585", status.status_code
      assert_nil status.paid_amount
      refute status.paid?
      refute status.denied?
    end
  end

  def test_a_supplied_table_answers_undetermined_for_an_identifier_it_does_not_list
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-ONLY:
        category: pending
        category_code: "P1"
        status_code: "45"
        paid_amount: null
        paid_date: null
    YAML
      client = Corvid::Rcm::FixtureClearinghouseClient.new(claim_statuses: path, clock: FIXED_CLOCK)
      status = client.check_claim_status("CLM-ST-PAID")

      assert_equal :undetermined, status.category
      assert_equal "CLM-ST-PAID", status.claim_identifier
      assert_nil status.paid_amount
    end
  end

  def test_fixture_loader_refuses_an_unknown_row_field
    expected_row = {
      "category" => "pending",
      "category_code" => "P1",
      "status_code" => "20",
      "paid_amount" => nil,
      "paid_date" => nil,
      "extra_field" => true
    }
    path = write_claim_status_table(<<~YAML, "SYN-740-UNKNOWN" => expected_row)
      SYN-740-UNKNOWN:
        category: pending
        category_code: "P1"
        status_code: "20"
        paid_amount: null
        paid_date: null
        extra_field: true
    YAML

    assert_fixture_load_refusal(UNKNOWN_FIELD_MESSAGE, path, "SYN-740-UNKNOWN")
  end

  def test_fixture_loader_refuses_a_non_string_category_code
    expected_row = {
      "category" => "pending",
      "category_code" => 12,
      "status_code" => "20",
      "paid_amount" => nil,
      "paid_date" => nil
    }
    path = write_claim_status_table(<<~YAML, "SYN-740-CODE-TYPE" => expected_row)
      SYN-740-CODE-TYPE:
        category: pending
        category_code: 12
        status_code: "20"
        paid_amount: null
        paid_date: null
    YAML

    assert_fixture_load_refusal(CATEGORY_CODE_STRING_MESSAGE, path, "SYN-740-CODE-TYPE")
  end

  def test_fixture_loader_refuses_an_impossible_calendar_paid_date
    expected_row = {
      "category" => "finalized_paid",
      "category_code" => "F1",
      "status_code" => "65",
      "paid_amount" => "10.00",
      "paid_date" => "2026-02-30"
    }
    path = write_claim_status_table(<<~YAML, "SYN-740-BAD-DATE" => expected_row)
      SYN-740-BAD-DATE:
        category: finalized_paid
        category_code: "F1"
        status_code: "65"
        paid_amount: "10.00"
        paid_date: "2026-02-30"
    YAML

    assert_fixture_load_refusal(INVALID_CALENDAR_DATE_MESSAGE, path, "SYN-740-BAD-DATE")
  end

  def test_fixture_loader_accepts_one_well_formed_row_and_answers_for_it
    expected_row = {
      "category" => "pending",
      "category_code" => "P1",
      "status_code" => "20",
      "paid_amount" => nil,
      "paid_date" => nil
    }
    path = write_claim_status_table(<<~YAML, "SYN-740-VALID" => expected_row)
      SYN-740-VALID:
        category: pending
        category_code: "P1"
        status_code: "20"
        paid_amount: null
        paid_date: null
    YAML

    client = Corvid::Rcm::FixtureClearinghouseClient.new(claim_statuses: path, clock: FIXED_CLOCK)
    status = client.check_claim_status("SYN-740-VALID")

    assert_equal "SYN-740-VALID", status.claim_identifier
    assert_equal :pending, status.category
    assert_equal "P1", status.category_code
    assert_equal "20", status.status_code
    assert_nil status.paid_amount
    assert_nil status.paid_date
    assert_equal FIXED_CLOCK.call, status.as_of
    assert status.pending?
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

  # == gate round 1 (#740) ===================================================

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

  # -- 2. a non-canonical status code is never trusted -----------------------

  def test_fixture_loader_refuses_a_paid_row_with_a_non_canonical_status_code
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-PADDED:
        category: finalized_paid
        category_code: "F1"
        status_code: "585 "
        paid_amount: "9.00"
        paid_date: null
    YAML
      assert_fixture_load_refusal(category_disagrees_message, path, "SYN-740-PADDED")
    end
  end

  # -- 3. a not_found row carries no codes and no payer control number -------

  def test_fixture_loader_refuses_a_not_found_row_with_a_status_code
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-NF-STATUS:
        category: not_found
        category_code: null
        status_code: "65"
        paid_amount: null
        paid_date: null
    YAML
      assert_fixture_load_raises(path, "SYN-740-NF-STATUS")
    end
  end

  def test_fixture_loader_refuses_a_not_found_row_with_a_payer_control_number
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-NF-PCN:
        payer_control_number: "PCN-SYN-740"
        category: not_found
        category_code: null
        status_code: null
        paid_amount: null
        paid_date: null
    YAML
      assert_fixture_load_raises(path, "SYN-740-NF-PCN")
    end
  end

  # -- 4. duplicate YAML keys --------------------------------------------------

  def test_fixture_loader_refuses_the_same_claim_identifier_twice
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-TWICE:
        category: finalized_denied
        category_code: "F2"
        status_code: "585"
        paid_amount: null
        paid_date: null
      SYN-740-TWICE:
        category: finalized_paid
        category_code: "F1"
        status_code: "65"
        paid_amount: "10.00"
        paid_date: "2026-08-15"
    YAML
      assert_fixture_load_raises(path, "SYN-740-TWICE")
    end
  end

  def test_fixture_loader_refuses_a_row_that_repeats_category
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-TWO-CATEGORIES:
        category: finalized_denied
        category: finalized_paid
        category_code: "F1"
        status_code: "65"
        paid_amount: "10.00"
        paid_date: "2026-08-15"
    YAML
      assert_fixture_load_raises(path, "SYN-740-TWO-CATEGORIES")
    end
  end

  # -- 5. the clock reading must be a Time -------------------------------------

  { "nil" => -> { nil }, "a_string" => -> { "2026-09-01" } }.each do |label, bad_clock|
    %w[CLM-ST-PAID CLM-ST-NO-ROW-0001].each do |identifier|
      name = "test_check_claim_status_for_#{identifier.gsub(/\W/, '_')}_refuses_a_clock_returning_#{label}"

      define_method(name) do
        client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: bad_clock)
        error = assert_raises(ArgumentError) { client.check_claim_status(identifier) }

        assert_equal "clock must return a Time", error.message
      end
    end
  end

  # -- 6. as_of is a frozen copy of the clock reading --------------------------

  def test_check_claim_status_stores_a_frozen_copy_of_the_clock_reading
    reading = Time.utc(2026, 9, 1, 12, 0, 0)
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: -> { reading })

    %w[CLM-ST-PAID CLM-ST-NO-ROW-0001].each do |identifier|
      status = client.check_claim_status(identifier)

      assert status.as_of.frozen?, identifier
      assert_equal reading, status.as_of
    end
    refute reading.frozen?, "the clock's own Time must not be frozen"
  end

  # -- 8. more invisible identifiers --------------------------------------------

  MORE_INVISIBLE_CLAIM_IDENTIFIERS.each do |label, blank|
    define_method("test_check_claim_status_refuses_an_identifier_made_only_of_#{label}") do
      error = assert_raises(ArgumentError) { @client.check_claim_status(blank) }

      assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
      refute_includes error.message, blank
    end
  end

  # == gate round 2 (#740) ===================================================

  GATE_2_INVISIBLE_CLAIM_IDENTIFIERS = {
    "private_use" => "\u{E000}",
    "unassigned_code_point" => "͸",
    "object_replacement_character" => "￼",
    "noncharacter" => "￿"
  }.freeze

  # -- 2. merge keys, multiple documents, empty files --------------------------

  def test_fixture_loader_refuses_a_row_with_a_merge_key
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-MERGE:
        category: finalized_denied
        category_code: "F2"
        status_code: "585"
        paid_amount: null
        paid_date: null
        <<: {category: finalized_paid, category_code: "F1", status_code: "65", paid_amount: "999.00"}
    YAML
      assert_fixture_load_raises(path, "SYN-740-MERGE")
    end
  end

  def test_fixture_loader_refuses_a_row_that_leads_with_a_merge_key
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-MERGE-FIRST:
        <<: {category: finalized_paid, category_code: "F1", status_code: "65", paid_amount: "999.00"}
        category: finalized_denied
        category_code: "F2"
        status_code: "585"
        paid_date: null
    YAML
      assert_fixture_load_raises(path, "SYN-740-MERGE-FIRST")
    end
  end

  def test_fixture_loader_refuses_a_top_level_merge_key
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-TOP:
        category: finalized_denied
        category_code: "F2"
        status_code: "585"
        paid_amount: null
        paid_date: null
      <<: {SYN-740-TOP: {category: finalized_paid, category_code: "F1", status_code: "65", paid_amount: "999.00"}}
    YAML
      assert_fixture_load_raises(path, "SYN-740-TOP")
    end
  end

  def test_fixture_loader_refuses_a_file_with_two_yaml_documents
    with_claim_status_tempfile(<<~YAML) do |path|
      ---
      SYN-740-DOC:
        category: finalized_denied
        category_code: "F2"
        status_code: "585"
        paid_amount: null
        paid_date: null
      ---
      SYN-740-DOC:
        category: finalized_paid
        category_code: "F1"
        status_code: "65"
        paid_amount: "999.00"
        paid_date: null
    YAML
      assert_fixture_load_raises(path, "SYN-740-DOC")
    end
  end

  def test_fixture_loader_refuses_an_empty_file_with_an_argument_error
    with_claim_status_tempfile("") do |path|
      assert_fixture_load_raises(path, "SYN-740-EMPTY")
    end
  end

  def test_fixture_loader_refuses_a_comment_only_file_with_an_argument_error
    with_claim_status_tempfile("# Synthetic table with no rows.\n") do |path|
      assert_fixture_load_raises(path, "SYN-740-EMPTY")
    end
  end

  # -- 1 and 3. a finalized or pending row must name its status code ------------

  {
    "pending" => [ "P1", "null" ],
    "finalized_paid" => [ "F1", '"10.00"' ],
    "finalized_denied" => [ "F2", "null" ]
  }.each do |category, (category_code, paid_amount)|
    define_method("test_fixture_loader_refuses_a_#{category}_row_with_a_null_status_code") do
      with_claim_status_tempfile(<<~YAML) do |path|
        SYN-740-NO-STATUS:
          category: #{category}
          category_code: "#{category_code}"
          status_code: null
          paid_amount: #{paid_amount}
          paid_date: null
      YAML
        assert_fixture_load_raises(path, "SYN-740-NO-STATUS")
      end
    end

    define_method("test_fixture_loader_refuses_a_#{category}_row_that_omits_status_code") do
      with_claim_status_tempfile(<<~YAML) do |path|
        SYN-740-NO-STATUS:
          category: #{category}
          category_code: "#{category_code}"
          paid_amount: #{paid_amount}
      YAML
        assert_fixture_load_raises(path, "SYN-740-NO-STATUS")
      end
    end
  end

  # -- 3. coverage: existing loader guards ---------------------------------------

  { "exponent" => "1e2", "one_decimal_place" => "125.4", "leading_space" => " 1.00",
    "three_decimal_places" => "1.000" }.each do |label, paid_amount|
    define_method("test_fixture_loader_refuses_a_paid_amount_string_with_#{label}") do
      with_claim_status_tempfile(<<~YAML) do |path|
        SYN-740-AMOUNT:
          category: finalized_paid
          category_code: "F1"
          status_code: "65"
          paid_amount: "#{paid_amount}"
          paid_date: null
      YAML
        assert_fixture_load_refusal(PAID_AMOUNT_STRING_MESSAGE, path, "SYN-740-AMOUNT")
      end
    end
  end

  def test_fixture_loader_accepts_a_two_decimal_paid_amount_string
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-AMOUNT:
        category: finalized_paid
        category_code: "F1"
        status_code: "65"
        paid_amount: "1.00"
        paid_date: null
    YAML
      client = Corvid::Rcm::FixtureClearinghouseClient.new(claim_statuses: path, clock: FIXED_CLOCK)

      assert_equal BigDecimal("1.00"), client.check_claim_status("SYN-740-AMOUNT").paid_amount
    end
  end

  { "a_string" => '"pending"', "a_list" => "[pending, P1]", "null" => "null", "a_number" => "12" }.each do |label, row|
    define_method("test_fixture_loader_refuses_a_row_that_is_#{label}") do
      with_claim_status_tempfile("SYN-740-NOT-A-ROW: #{row}\n") do |path|
        assert_fixture_load_raises(path, "SYN-740-NOT-A-ROW")
      end
    end
  end

  def test_fixture_loader_refuses_a_table_that_is_a_list
    with_claim_status_tempfile("- SYN-740-LIST\n") do |path|
      assert_fixture_load_raises(path, "SYN-740-LIST")
    end
  end

  { "a_space" => '" "', "a_no_break_space" => '" "', "a_number" => "42" }.each do |label, value|
    define_method("test_fixture_loader_refuses_a_payer_control_number_that_is_#{label}") do
      with_claim_status_tempfile(<<~YAML) do |path|
        SYN-740-PCN:
          payer_control_number: #{value}
          category: pending
          category_code: "P1"
          status_code: "45"
          paid_amount: null
          paid_date: null
      YAML
        assert_fixture_load_raises(path, "SYN-740-PCN")
      end
    end
  end

  # -- 4. subclasses -------------------------------------------------------------

  def test_check_claim_status_refuses_a_clock_returning_a_time_subclass
    reading = Class.new(Time).utc(2026, 9, 1, 12, 0, 0)
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: -> { reading })

    %w[CLM-ST-PAID CLM-ST-NO-ROW-0001].each do |identifier|
      error = assert_raises(ArgumentError, identifier) { client.check_claim_status(identifier) }

      assert_equal "clock must return a Time", error.message
    end
  end

  def test_check_claim_status_refuses_a_string_subclass_identifier
    identifier = Class.new(String).new("CLM-ST-PAID")
    error = assert_raises(ArgumentError) { @client.check_claim_status(identifier) }

    assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
  end

  # -- 6. more invisible identifiers ----------------------------------------------

  GATE_2_INVISIBLE_CLAIM_IDENTIFIERS.each do |label, blank|
    define_method("test_check_claim_status_refuses_an_identifier_made_only_of_#{label}") do
      error = assert_raises(ArgumentError) { @client.check_claim_status(blank) }

      assert_equal INVALID_CLAIM_IDENTIFIER_MESSAGE, error.message
      refute_includes error.message, blank
    end
  end

  # == gate round 3 (#740) ===================================================

  # -- 1. explicit YAML tags in a canned-status table ---------------------------

  def test_fixture_loader_refuses_a_binary_tagged_key_that_repeats_a_claim_identifier
    with_claim_status_tempfile(<<~YAML) do |path|
      CLM-A:
        category: finalized_denied
        category_code: "F2"
        status_code: "585"
        paid_amount: null
        paid_date: null
      !binary "Q0xNLUE=":
        category: finalized_paid
        category_code: "F1"
        status_code: "65"
        paid_amount: "999.00"
        paid_date: null
    YAML
      assert_fixture_load_raises(path, "CLM-A")
    end
  end

  def test_fixture_loader_refuses_a_tagged_field_key_inside_a_row
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-TAGGED-FIELD:
        !!str category: pending
        category_code: "P1"
        status_code: "45"
        paid_amount: null
        paid_date: null
    YAML
      assert_fixture_load_raises(path, "SYN-740-TAGGED-FIELD")
    end
  end

  def test_fixture_loader_refuses_a_tagged_field_value_inside_a_row
    with_claim_status_tempfile(<<~YAML) do |path|
      SYN-740-TAGGED-VALUE:
        category: pending
        category_code: !!str P1
        status_code: "45"
        paid_amount: null
        paid_date: null
    YAML
      assert_fixture_load_raises(path, "SYN-740-TAGGED-VALUE")
    end
  end

  # -- 2. submit_claim keeps main's clock rule -----------------------------------

  def test_submit_claim_accepts_a_time_subclass_clock_while_check_claim_status_refuses_it
    time_subclass = Class.new(Time)
    client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: -> { time_subclass.now })

    acknowledgment = client.submit_claim(Factory.claim)

    assert_kind_of Corvid::Rcm::Acknowledgment, acknowledgment
    assert_equal 1, client.submitted.size
    assert_equal 1, client.fetch_acknowledgments.size

    error = assert_raises(ArgumentError) { client.check_claim_status("CLM-ST-PAID") }
    assert_equal "clock must return a Time", error.message
  end

  # -- 3. the clock must be callable ----------------------------------------------

  { "nil" => nil, "a_string" => "2026-09-01", "a_time" => Time.utc(2026, 9, 1), "an_object" => Object.new }
    .each do |label, bad_clock|
    define_method("test_a_clock_that_is_#{label}_is_refused_when_the_client_is_built") do
      assert_raises(ArgumentError) { Corvid::Rcm::FixtureClearinghouseClient.new(clock: bad_clock) }
    end
  end

  # -- 4. paid_date is a frozen copy per answer -------------------------------------

  def test_two_paid_answers_do_not_share_one_date_object
    first = @client.check_claim_status("CLM-ST-PAID")
    second = @client.check_claim_status("CLM-ST-PAID")

    assert_equal Date.new(2026, 8, 15), first.paid_date
    assert_equal first.paid_date, second.paid_date
    assert first.paid_date.frozen?
    assert second.paid_date.frozen?
    refute_same first.paid_date, second.paid_date
  end

  private

  def assert_fixture_load_raises(path, claim_identifier)
    error = assert_raises(ArgumentError) do
      Corvid::Rcm::FixtureClearinghouseClient.new(claim_statuses: path, clock: FIXED_CLOCK)
    end

    refute_includes error.message, claim_identifier
  end

  # Read lazily so a missing ClaimStatus fails each claim-status test, not the file load.
  def category_disagrees_message
    Corvid::Rcm::ClaimStatus::CATEGORY_DISAGREES
  end

  # Synthetic canned table in a Tempfile, removed when the block returns.
  def with_claim_status_tempfile(yaml_body)
    Tempfile.create([ "corvid-claim-statuses-", ".yml" ]) do |file|
      file.write(yaml_body)
      file.flush
      yield file.path
    end
  end

  def write_claim_status_table(yaml_body, expected_rows)
    path = File.join(@tmpdir, "claim_statuses_#{SecureRandom.hex(4)}.yml")
    File.write(path, yaml_body)
    loaded = YAML.safe_load(File.read(path))

    expected_rows.each do |identifier, expected|
      assert_equal expected, loaded.fetch(identifier)
    end

    path
  end

  def assert_fixture_load_refusal(expected_message, path, claim_identifier)
    error = assert_raises(ArgumentError) do
      Corvid::Rcm::FixtureClearinghouseClient.new(claim_statuses: path, clock: FIXED_CLOCK)
    end

    assert_equal expected_message, error.message
    refute_includes error.message, claim_identifier
  end
end
