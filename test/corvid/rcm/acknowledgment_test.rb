# frozen_string_literal: true

require "minitest/autorun"
require "corvid"
require "corvid/rcm"

class Corvid::Rcm::AcknowledgmentTest < Minitest::Test
  def test_acknowledgment_without_raw_reference_defaults_to_nil
    ack = Corvid::Rcm::Acknowledgment.new(
      claim_identifier: "CLM-1",
      trace_number: "ACK-1",
      outcome: :accepted
    )

    assert_nil ack.raw_reference
  end

  def test_acknowledgment_round_trips_raw_reference
    ack = Corvid::Rcm::Acknowledgment.new(
      claim_identifier: "CLM-1",
      trace_number: "ACK-1",
      outcome: :accepted,
      raw_reference: "ref-1"
    )

    assert_equal "ref-1", ack.raw_reference
  end

  def test_existing_keyword_callers_still_construct_acknowledgments
    ack = Corvid::Rcm::Acknowledgment.new(
      claim_identifier: "CLM-2001",
      trace_number: "ACK-CLM-2001",
      outcome: :accepted,
      transaction_set: "277CA",
      received_at: Time.utc(2026, 9, 1, 12, 0, 0),
      edits: []
    )

    assert ack.accepted?
    assert_nil ack.raw_reference
  end

  def test_acknowledgment_edits_array_is_frozen
    edit = Corvid::Rcm::AcknowledgmentEdit.new(code: "A7:562", description: "missing NPI")
    ack = Corvid::Rcm::Acknowledgment.new(
      claim_identifier: "CLM-1",
      trace_number: "ACK-1",
      outcome: :rejected,
      edits: [ edit ]
    )

    assert ack.edits.frozen?
    assert_raises(FrozenError) { ack.edits << edit }
  end

  def test_acknowledgment_edits_do_not_alias_the_callers_array
    edits = [
      Corvid::Rcm::AcknowledgmentEdit.new(code: "A7:562", description: "missing NPI")
    ]
    ack = Corvid::Rcm::Acknowledgment.new(
      claim_identifier: "CLM-1",
      trace_number: "ACK-1",
      outcome: :rejected,
      edits: edits
    )

    edits.clear

    refute_empty ack.edits
    assert_equal 1, ack.edits.length
  end

  # -- identity strings are owned, frozen copies (#739) ----------------------
  #
  # The value type already freezes its own `edits`. Its identity strings get
  # the same treatment, so no builder can hand out an acknowledgment that a
  # caller can re-attribute by mutating a String in place.

  IDENTITY_STRING_FIELDS = {
    claim_identifier: "CLM-IDENTITY-0739",
    trace_number: "ACK-CLM-IDENTITY-0739",
    transaction_set: "277CA",
    raw_reference: "ref-identity-0739"
  }.freeze

  def acknowledgment_from_mutable_strings
    given = IDENTITY_STRING_FIELDS.transform_values { |value| +value }
    [ given, Corvid::Rcm::Acknowledgment.new(outcome: :rejected, **given) ]
  end

  def test_mutable_identity_strings_are_stored_frozen
    _given, ack = acknowledgment_from_mutable_strings

    IDENTITY_STRING_FIELDS.each_key do |field|
      assert_predicate ack.public_send(field), :frozen?, "#{field} must be stored frozen"
      assert_raises(FrozenError, "#{field} must refuse clear") { ack.public_send(field).clear }
    end
  end

  def test_mutable_identity_strings_are_not_shared_with_the_caller
    given, ack = acknowledgment_from_mutable_strings

    IDENTITY_STRING_FIELDS.each_key do |field|
      refute_same given.fetch(field), ack.public_send(field), "#{field} is the caller's own String"
    end

    given.each_value { |value| value.replace("CLM-OTHER-9999") }

    IDENTITY_STRING_FIELDS.each do |field, original|
      assert_equal original, ack.public_send(field), "#{field} followed the caller's mutation"
    end
  end

  def test_freezing_identity_strings_does_not_freeze_the_callers_strings
    given, _ack = acknowledgment_from_mutable_strings

    given.each do |field, value|
      refute_predicate value, :frozen?, "the caller's #{field} String was frozen in place"
    end
  end

  # -- #739 review round 5 (received_at and a single identifier read) --------
  #
  # A Time can be changed in place: `localtime` rewrites its offset, and with
  # it the calendar date it reports. `received_at` is therefore stored like
  # the identity strings: a frozen copy, never the caller's own object.

  def acknowledgment_received_at(received_at)
    Corvid::Rcm::Acknowledgment.new(
      claim_identifier: "CLM-RECEIVED-0739",
      trace_number: "ACK-CLM-RECEIVED-0739",
      outcome: :rejected,
      received_at: received_at
    )
  end

  def test_received_at_is_stored_frozen
    ack = acknowledgment_received_at(Time.utc(2026, 9, 1, 23, 30))

    assert_predicate ack.received_at, :frozen?
    assert_raises(FrozenError) { ack.received_at.localtime("+09:00") }
  end

  def test_received_at_is_not_the_callers_time_object
    given = Time.utc(2026, 9, 1, 23, 30)
    ack = acknowledgment_received_at(given)

    refute_same given, ack.received_at, "received_at is the caller's own Time"
    assert_equal given, ack.received_at
  end

  def test_received_at_does_not_follow_the_callers_time
    given = Time.utc(2026, 9, 1, 23, 30)
    ack = acknowledgment_received_at(given)

    given.localtime("+09:00")

    assert_equal 0, ack.received_at.utc_offset
    assert_equal Date.new(2026, 9, 1), ack.received_at.to_date
  end

  def test_freezing_received_at_does_not_freeze_the_callers_time
    given = Time.utc(2026, 9, 1, 23, 30)
    acknowledgment_received_at(given)

    refute_predicate given, :frozen?, "the caller's Time was frozen in place"
  end

  def test_a_nil_received_at_stays_nil
    assert_nil acknowledgment_received_at(nil).received_at
  end
end
