# frozen_string_literal: true

require "test_helper"

class Corvid::DenialWorkItemTest < ActiveSupport::TestCase
  include ActiveSupport::Testing::TimeHelpers

  TENANT = "tnt_example"
  OTHER_TENANT = "tnt_other"

  test "new items default to open status" do
    with_tenant(TENANT) do
      item = create_item(work_queue: "authorization")
      assert_equal "open", item.status
    end
  end

  test "open_in_queue returns open tenant items in that queue oldest first" do
    with_tenant(TENANT) do
      first = create_item(work_queue: "authorization", remittance_digest: "dig-a")
      travel 1.second
      second = create_item(work_queue: "authorization", remittance_digest: "dig-b")

      listed = Corvid::DenialWorkItem.open_in_queue(:authorization)
      assert_equal [ first.id, second.id ], listed.map(&:id)
    end
  end

  test "open_in_queue accepts a string queue name" do
    with_tenant(TENANT) do
      item = create_item(work_queue: "human_review")

      assert_includes Corvid::DenialWorkItem.open_in_queue("human_review"), item
    end
  end

  test "open_in_queue is tenant scoped" do
    mine = with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-SCOPE-A")
      create_item(claim_submission: claim, work_queue: "authorization", remittance_digest: "dig-scope-a")
    end

    with_tenant(OTHER_TENANT) do
      claim = create_claim("CLM-DWI-SCOPE-B")
      create_item(claim_submission: claim, work_queue: "authorization", remittance_digest: "dig-scope-b")
    end

    with_tenant(TENANT) do
      listed = Corvid::DenialWorkItem.open_in_queue("authorization")
      assert_equal [ mine ], listed.to_a
    end
  end

  test "assign_to! sets assigned_to_identifier" do
    with_tenant(TENANT) do
      item = create_item
      item.assign_to!("staff_001")
      assert_equal "staff_001", item.reload.assigned_to_identifier
    end
  end

  test "assign_to! with the same identifier again is a no-op" do
    with_tenant(TENANT) do
      item = create_item
      item.assign_to!("staff_001")
      item.assign_to!("staff_001")
      assert_equal "staff_001", item.reload.assigned_to_identifier
    end
  end

  test "assign_to! raises AssignmentRefused when already assigned to someone else" do
    with_tenant(TENANT) do
      item = create_item
      item.assign_to!("staff_001")

      assert_raises(Corvid::DenialWorkItem::AssignmentRefused) do
        item.assign_to!("staff_002")
      end
    end
  end

  test "assign_to! raises AssignmentRefused when the item is closed" do
    with_tenant(TENANT) do
      item = create_item(status: "closed")
      assert_raises(Corvid::DenialWorkItem::AssignmentRefused) do
        item.assign_to!("staff_001")
      end
    end
  end

  test "assign_to! raises AssignmentRefused for blank or malformed staff identifiers" do
    with_tenant(TENANT) do
      item = create_item
      [ "", "bad identifier", "x" * 65 ].each do |bad|
        assert_raises(Corvid::DenialWorkItem::AssignmentRefused) do
          item.assign_to!(bad)
        end
      end
    end
  end

  test "assign_to! on a stale in-memory row is refused after another instance assigns" do
    with_tenant(TENANT) do
      item = create_item
      stale = Corvid::DenialWorkItem.find(item.id)
      item.assign_to!("staff_001")

      assert_raises(Corvid::DenialWorkItem::AssignmentRefused) do
        stale.assign_to!("staff_002")
      end
    end
  end

  test "tenant claim_submission remittance_digest is unique at the database" do
    with_tenant(TENANT) do
      claim = create_claim("CLM-DWI-UNIQ")
      digest = "digest-uniq-001"
      create_item(claim_submission: claim, remittance_digest: digest)

      duplicate = Corvid::DenialWorkItem.new(
        claim_submission: claim,
        tenant_identifier: TENANT,
        work_queue: "authorization",
        outcome: "denied",
        status: "open",
        adjustment_codes: %w[CO-197],
        billed_amount_cents: 40_000,
        paid_amount_cents: 0,
        adjustment_amount_cents: 40_000,
        patient_responsibility_cents: 0,
        currency_iso: "USD",
        remittance_digest: digest
      )

      assert_raises(ActiveRecord::RecordNotUnique) { duplicate.save!(validate: false) }
    end
  end

  private

  def create_claim(claim_identifier, billed: 400.0)
    Corvid::ClaimSubmission.create!(
      patient_identifier: "pt_example_1",
      claim_type: "professional",
      claim_identifier: claim_identifier,
      service_date: Date.new(2001, 3, 17),
      status: "accepted",
      submitted_at: 2.days.ago,
      billed_amount: billed
    )
  end

  def create_item(claim_submission: nil, **attrs)
    claim_submission ||= create_claim("CLM-DWI-#{SecureRandom.hex(3)}")
    Corvid::DenialWorkItem.create!(
      {
        claim_submission: claim_submission,
        tenant_identifier: attrs[:tenant_identifier] || Corvid::TenantContext.current_tenant_identifier,
        work_queue: "authorization",
        outcome: "denied",
        status: "open",
        adjustment_codes: %w[CO-197],
        billed_amount_cents: 40_000,
        paid_amount_cents: 0,
        adjustment_amount_cents: 40_000,
        patient_responsibility_cents: 0,
        currency_iso: "USD",
        remittance_digest: "dig-#{SecureRandom.hex(4)}"
      }.merge(attrs)
    )
  end
end
