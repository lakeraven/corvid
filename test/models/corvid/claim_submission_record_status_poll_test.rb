# frozen_string_literal: true

require "test_helper"

class Corvid::ClaimSubmissionRecordStatusPollTest < ActiveSupport::TestCase
  TENANT = "tnt_rec_status_poll"
  FACILITY = "fac_rec_status_poll"

  ALLOWED_KEYS = %i[
    status last_checked_at paid_amount_cents adjustment_amount_cents paid_date
  ].freeze
  setup do
    @poll_at = Time.zone.parse("2025-08-02 14:00:00 UTC")
  end

  test "record_status_poll! rejects billed_amount_cents key without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-KEY-BILLED")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "accepted",
          last_checked_at: @poll_at,
          billed_amount_cents: 1
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects claim_identifier key without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-KEY-ID")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "accepted",
          last_checked_at: @poll_at,
          claim_identifier: "CLM-OTHER"
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects submitted_at key without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-KEY-SUB")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "accepted",
          last_checked_at: @poll_at,
          submitted_at: 1.year.ago
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  %w[submitted draft error].each do |invalid_status|
    test "record_status_poll! rejects status #{invalid_status} without writing" do
      with_tenant(TENANT) do
        claim = sent_claim(claim_identifier: "CLM-POLL-ST-#{invalid_status.upcase}")
        snapshot = row_snapshot(claim)

        assert_raises(ArgumentError) do
          claim.record_status_poll!(status: invalid_status, last_checked_at: @poll_at)
        end

        assert_row_unchanged(claim, snapshot)
      end
    end
  end

  test "record_status_poll! rejects Float paid_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-TYPE-FLOAT")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 100.0
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects negative paid_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-TYPE-NEG")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: -1
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects String paid_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-TYPE-STR")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: "9000"
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects negative adjustment_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-TYPE-ADJ-NEG")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 1_000,
          adjustment_amount_cents: -5
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects paid_date that is not a Date without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-TYPE-PDATE")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 1_000,
          paid_date: "2025-07-01"
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! treats string billed_amount_cents key like symbol key and refuses" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-STR-KEY")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          "status" => "accepted",
          "last_checked_at" => @poll_at,
          "billed_amount_cents" => 1
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! refuses poll write when stored status is paid" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-STORED-PAID")
      claim.update_columns(status: "paid", paid_amount_cents: 8_000)
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(status: "accepted", last_checked_at: @poll_at)
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! raises when PRC-linked receiver has unsaved status and leaves stored accepted" do
    with_tenant(TENANT) do
      claim = prc_linked_sent_claim_accepted!("REF-POLL-UNSAVED-PRC", "CLM-POLL-UNSAVED-PRC")
      claim.status = "submitted"
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(last_checked_at: @poll_at)
      end

      assert_row_unchanged(claim, snapshot)
      assert_equal "accepted", claim.reload.status
    end
  end

  test "record_status_poll! raises when receiver has unsaved billed_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-UNSAVED-BILLED")
      claim.billed_amount_cents = 1
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(status: "accepted", last_checked_at: @poll_at)
      end

      assert_row_unchanged(claim, snapshot)
      assert_equal 50_000, claim.reload.billed_amount_cents
    end
  end

  test "record_status_poll! raises when receiver has unsaved claim_identifier without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-UNSAVED-ID")
      claim.claim_identifier = "CLM-POLL-UNSAVED-OTHER"
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(status: "accepted", last_checked_at: @poll_at)
      end

      assert_row_unchanged(claim, snapshot)
      assert_equal "CLM-POLL-UNSAVED-ID", claim.reload.claim_identifier
    end
  end

  test "record_status_poll! allows only poll keys and allowed statuses" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-OK")
      paid_on = Date.new(2025, 7, 1)

      travel_to @poll_at do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 9_000,
          adjustment_amount_cents: 500,
          paid_date: paid_on
        )
      end

      claim.reload
      assert_equal "paid", claim.status
      assert_equal 9_000, claim.paid_amount_cents
      assert_equal 500, claim.adjustment_amount_cents
      assert_equal paid_on, claim.paid_date
      assert_equal @poll_at, claim.last_checked_at
    end
  end

  test "record_status_poll! rejects paid without paid_amount_cents key without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-PAID-NOAMT-1")
      snapshot = row_snapshot(claim)

      err = assert_raises(ArgumentError) do
        claim.record_status_poll!(status: "paid", last_checked_at: @poll_at)
      end
      assert_match(/paid amount/i, err.message)

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects paid with nil paid_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-PAID-NOAMT-2")
      snapshot = row_snapshot(claim)

      err = assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: nil
        )
      end
      assert_match(/paid amount/i, err.message)

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects paid with zero paid_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-PAID-NOAMT-3")
      snapshot = row_snapshot(claim)

      err = assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 0
        )
      end
      assert_match(/paid amount/i, err.message)

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects string-keyed paid without paid_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-PAID-NOAMT-4")
      snapshot = row_snapshot(claim)

      err = assert_raises(ArgumentError) do
        claim.record_status_poll!(
          "status" => "paid",
          "last_checked_at" => @poll_at
        )
      end
      assert_match(/paid amount/i, err.message)

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects paid without paid_amount_cents when row already stores paid cents" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-PAID-NOAMT-STORED")
      claim.update_columns(paid_amount_cents: 8_000)
      snapshot = row_snapshot(claim)

      err = assert_raises(ArgumentError) do
        claim.record_status_poll!(status: "paid", last_checked_at: @poll_at)
      end
      assert_match(/paid amount/i, err.message)

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects String subclass status that bypasses paid amount equality without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-PAID-SLY")
      snapshot = row_snapshot(claim)
      sly_paid = Class.new(String) { def ==(_) = false }.new("paid")

      assert_raises(ArgumentError) do
        claim.record_status_poll!(status: sly_paid, last_checked_at: @poll_at)
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  # -- payment policy: paid amount vs stored billed (Rule 2) ------------------

  test "record_status_poll! rejects paid amount above stored billed_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-OVER-BILLED")
      snapshot = row_snapshot(claim)

      err = assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 60_000
        )
      end
      assert_match(/billed/i, err.message)

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects paid when stored billed_amount_cents is nil without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-NIL-BILLED")
      claim.update_columns(billed_amount_cents: nil)
      snapshot = row_snapshot(claim)

      err = assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 1_000
        )
      end
      assert_match(/billed/i, err.message)

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! uses database billed_amount_cents not in-memory when capping paid" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-DB-BILLED")
      Corvid::ClaimSubmission.where(id: claim.id).update_all(billed_amount_cents: 100)
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 1_000
        )
      end

      assert_row_unchanged(claim, snapshot)
      assert_equal 100, claim.reload.billed_amount_cents
    end
  end

  test "record_status_poll! allows paid amount equal to stored billed_amount_cents from database" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-EQ-BILLED")
      Corvid::ClaimSubmission.where(id: claim.id).update_all(billed_amount_cents: 1_000)

      travel_to @poll_at do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 1_000
        )
      end

      claim.reload
      assert_equal "paid", claim.status
      assert_equal 1_000, claim.paid_amount_cents
    end
  end

  # -- hardening: strict integer and status types -----------------------------

  class FakeIntegerCents < Object
    def is_a?(klass)
      klass == Integer || super
    end

    def kind_of?(klass)
      klass == Integer || super
    end

    def positive?
      true
    end

    def negative?
      false
    end

    def to_s
      "0"
    end

    alias to_str to_s

    def to_i
      0
    end

    def <=>(other)
      to_i <=> other.to_i
    end

    def >(other)
      to_i > other.to_i
    end
  end

  class FakePaidStatus < Object
    def to_str
      "paid"
    end

    def ==(other)
      other == "paid"
    end

    def eql?(other)
      other.eql?("paid")
    end

    def hash
      "paid".hash
    end
  end

  test "record_status_poll! rejects fake Integer paid_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-FAKE-PAID-CENTS")
      snapshot = row_snapshot(claim)
      fake = FakeIntegerCents.new

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: fake
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects fake Integer adjustment_amount_cents without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-FAKE-ADJ-CENTS")
      snapshot = row_snapshot(claim)
      fake = FakeIntegerCents.new

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 2_000,
          adjustment_amount_cents: fake
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects non-String status with paid to_str without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-FAKE-STATUS")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: FakePaidStatus.new,
          last_checked_at: @poll_at,
          paid_amount_cents: 1_000
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! writes paid when paid_amount_cents is positive" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-PAID-AMT-1")

      travel_to @poll_at do
        claim.record_status_poll!(
          status: "paid",
          last_checked_at: @poll_at,
          paid_amount_cents: 1
        )
      end

      claim.reload
      assert_equal "paid", claim.status
      assert_equal 1, claim.paid_amount_cents
      assert_equal @poll_at, claim.last_checked_at
    end
  end

  # -- billed cap on any passed paid_amount_cents (not only status paid) -------

  test "record_status_poll! rejects paid_amount_cents above billed without status paid without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-CAP-NO-ST")
      claim.update_columns(billed_amount_cents: 10_000)
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          last_checked_at: @poll_at,
          paid_amount_cents: 9_999_999
        )
      end

      assert_row_unchanged(claim, snapshot)
      assert_equal "accepted", claim.status
      assert_nil claim.paid_amount_cents
      assert_nil claim.last_checked_at
    end
  end

  test "record_status_poll! rejects paid_amount_cents when stored billed is nil for any poll status without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-CAP-NIL-BILLED")
      claim.update_columns(billed_amount_cents: nil)
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "denied",
          last_checked_at: @poll_at,
          paid_amount_cents: 5_000
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  # -- attributes container must be a real Hash copy ---------------------------

  class SlyPollAttributes < Hash
    def initialize(real_pairs)
      super()
      merge!(real_pairs)
    end

    def symbolize_keys
      self
    end

    def keys
      [ :last_checked_at ]
    end

    def key?(_key)
      false
    end

    def [](_key)
      nil
    end
  end

  class SymbolizeKeysShim
    def symbolize_keys
      { status: "paid", last_checked_at: Time.zone.parse("2025-08-02 14:00:00 UTC"), paid_amount_cents: 1_000 }
    end
  end

  test "record_status_poll! rejects lying Hash subclass without writing poll attrs" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-SLY-HASH")
      snapshot = row_snapshot(claim)
      prior_billed = claim.billed_amount_cents
      sly = SlyPollAttributes.new(
        status: "paid",
        paid_amount_cents: 9_999_999,
        billed_amount_cents: 1,
        last_checked_at: @poll_at
      )

      assert_raises(ArgumentError) do
        claim.record_status_poll!(sly)
      end

      claim.reload
      assert_equal snapshot["status"], claim.status
      assert_equal prior_billed, claim.billed_amount_cents
      assert_nil claim.paid_amount_cents
      assert_nil claim.last_checked_at
    end
  end

  test "record_status_poll! rejects Array poll attributes container without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-ARRAY-ATTRS")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          [ [ :status, "accepted" ], [ :last_checked_at, @poll_at ] ]
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects non-Hash object responding only to symbolize_keys without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-SHIM-ATTRS")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(SymbolizeKeysShim.new)
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  # -- remittance wins at model layer ------------------------------------------

  test "record_status_poll! rejects poll payment fields that differ from stored remittance without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-REM-CONFLICT")
      claim.update_columns(
        billed_amount_cents: 10_000,
        paid_amount_cents: 4_000,
        paid_date: Date.new(2025, 7, 20)
      )
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          paid_amount_cents: 9_000,
          paid_date: Date.new(2025, 8, 1),
          last_checked_at: @poll_at
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects non-paid poll status when row stores remittance without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-REM-DENIED")
      claim.update_columns(paid_amount_cents: 4_000)
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(status: "denied", last_checked_at: @poll_at)
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! records last_checked_at alone when row stores remittance" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-REM-TIME-ONLY")
      stored_paid_on = Date.new(2025, 7, 20)
      claim.update_columns(paid_amount_cents: 4_000, paid_date: stored_paid_on)
      prior_status = claim.status

      travel_to @poll_at do
        claim.record_status_poll!(last_checked_at: @poll_at)
      end

      claim.reload
      assert_equal prior_status, claim.status
      assert_equal 4_000, claim.paid_amount_cents
      assert_equal stored_paid_on, claim.paid_date
      assert_equal @poll_at, claim.last_checked_at
    end
  end

  test "record_status_poll! accepts paid poll matching every stored remittance payment field" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-REM-MATCH")
      stored_paid_on = Date.new(2025, 7, 20)
      claim.update_columns(
        billed_amount_cents: 10_000,
        paid_amount_cents: 4_000,
        paid_date: stored_paid_on
      )

      travel_to @poll_at do
        claim.record_status_poll!(
          status: "paid",
          paid_amount_cents: 4_000,
          paid_date: stored_paid_on,
          last_checked_at: @poll_at
        )
      end

      claim.reload
      assert_equal "paid", claim.status
      assert_equal 4_000, claim.paid_amount_cents
      assert_equal stored_paid_on, claim.paid_date
      assert_equal @poll_at, claim.last_checked_at
    end
  end

  class FakeStringPaidStatus < Object
    def is_a?(klass)
      klass == String || super
    end

    def kind_of?(klass)
      klass == String || super
    end

    def instance_of?(klass)
      klass == String || super
    end

    def to_str
      "paid"
    end

    def ==(other)
      other == "paid"
    end

    def eql?(other)
      other.eql?("paid")
    end

    def hash
      "paid".hash
    end
  end

  test "record_status_poll! rejects fake String status that overrides type checks without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-FAKE-STR-STATUS")
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: FakeStringPaidStatus.new,
          paid_amount_cents: 1_000,
          last_checked_at: @poll_at
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  class FakeDate < Object
    def instance_of?(klass)
      klass == Date || super
    end

    def is_a?(klass)
      klass == Date || super
    end

    def kind_of?(klass)
      klass == Date || super
    end

    def ==(_other)
      true
    end

    def to_date
      Date.new(2031, 1, 1)
    end
  end

  test "record_status_poll! rejects fake Date paid_date matching remittance without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-FAKE-DATE-REM")
      claim.update_columns(
        billed_amount_cents: 10_000,
        paid_amount_cents: 4_000,
        paid_date: Date.new(2025, 7, 20)
      )
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          paid_amount_cents: 4_000,
          paid_date: FakeDate.new,
          last_checked_at: @poll_at
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  test "record_status_poll! rejects fake Date paid_date without remittance without writing" do
    with_tenant(TENANT) do
      claim = sent_claim(claim_identifier: "CLM-POLL-FAKE-DATE-NO-REM")
      claim.update_columns(billed_amount_cents: 10_000)
      snapshot = row_snapshot(claim)

      assert_raises(ArgumentError) do
        claim.record_status_poll!(
          status: "paid",
          paid_amount_cents: 4_000,
          paid_date: FakeDate.new,
          last_checked_at: @poll_at
        )
      end

      assert_row_unchanged(claim, snapshot)
    end
  end

  private

  def sent_claim(claim_identifier:)
    Corvid::ClaimSubmission.create!(
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      patient_identifier: "pt_#{claim_identifier}",
      claim_type: "professional",
      status: "accepted",
      claim_identifier: claim_identifier,
      billed_amount_cents: 50_000,
      submitted_at: 2.days.ago
    )
  end

  def row_snapshot(claim)
    Corvid::ClaimSubmission.unscoped.find(claim.id).attributes.slice(*ALLOWED_KEYS.map(&:to_s), "status")
  end

  def assert_row_unchanged(claim, snapshot)
    claim.reload
    assert_same_value snapshot["status"], claim.status
    assert_same_value snapshot["last_checked_at"], claim.last_checked_at
    assert_same_value snapshot["paid_amount_cents"], claim.paid_amount_cents
    assert_same_value snapshot["adjustment_amount_cents"], claim.adjustment_amount_cents
    assert_same_value snapshot["paid_date"], claim.paid_date
  end

  def assert_same_value(expected, actual, msg = nil)
    expected.nil? ? assert_nil(actual, msg) : assert_equal(expected, actual, msg)
  end

  def referral_at(identifier)
    kase = Corvid::Case.create!(
      patient_identifier: "pt_#{identifier}",
      facility_identifier: FACILITY
    )
    Corvid::PrcReferral.create!(
      case: kase,
      referral_identifier: identifier,
      facility_identifier: FACILITY,
      tenant_identifier: TENANT
    )
  end

  def authorize!(referral)
    referral.submit!
    referral.begin_eligibility_review!
    checklist = referral.eligibility_checklist
    Corvid::EligibilityChecklist::NON_APPROVAL_ITEMS.each do |item|
      fields = Corvid::EligibilityChecklist::ITEM_FIELDS.fetch(item)
      kwargs = {}
      kwargs[:source] = "test_fixture" if fields.key?(:source)
      kwargs[:by] = "usr_submitter" if fields.key?(:by)
      checklist.verify_item!(item, **kwargs)
    end
    referral.reload
    referral.request_management_approval!
    referral.pending_approval_by = "usr_other"
    referral.approve_management!
    exhaust_alternate_resources!(referral)
    referral.verify_alternate_resources!
    referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
    referral.complete_priority_assignment!
    referral.authorize! if referral.may_authorize?
    referral.reload
  end

  def prc_linked_sent_claim_accepted!(referral_identifier, claim_identifier)
    referral = referral_at(referral_identifier)
    patient = referral.case.patient_identifier
    authorize!(referral)
    claim = Corvid::ClaimSubmission.new(
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      patient_identifier: patient,
      referral_identifier: referral_identifier,
      claim_type: "professional",
      service_date: Date.new(2025, 6, 15),
      billed_amount: 100.0,
      status: "draft"
    )
    claim.save!
    claim.update_columns(
      status: "accepted",
      claim_identifier: claim_identifier,
      submitted_at: 2.days.ago
    )
    claim.reload
  end
end
