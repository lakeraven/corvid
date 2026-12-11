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
    claim.reload.attributes.slice(*ALLOWED_KEYS.map(&:to_s), "status")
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
end
