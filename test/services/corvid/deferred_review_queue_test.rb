# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"
require_relative "../../support/delegating_adapter"
require_relative "../../support/db_constraint_helpers"

class Corvid::DeferredReviewQueueTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  include DbConstraintHelpers

  TENANT = "tnt_drvq_test"
  OTHER_TENANT = "tnt_drvq_other"
  FACILITY = "F-01"
  OTHER_FACILITY = "F-02"
  AMBIENT_TENANT = "tnt_drvq_ambient"
  STAFF = "staff_syn_drvq"

  class SummaryAdapter < DelegatingAdapter
    attr_reader :facility_identifiers_requested

    def initialize(summary)
      super(Corvid::Adapters::MockAdapter.new)
      @summary = summary
      @facility_identifiers_requested = []
    end

    def get_budget_summary(facility_identifier: nil)
      @facility_identifiers_requested << facility_identifier
      return @summary.call if @summary.respond_to?(:call) && !@summary.is_a?(Hash)

      @summary
    end
  end

  setup do
    Corvid::TenantContext.reset!
    @adapter = SummaryAdapter.new(default_produced_summary(remaining: 10_000.0))
  end

  teardown do
    Corvid::TenantContext.reset!
  end

  # -- constructor / tenant scope ------------------------------------------

  test "blank tenant raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::DeferredReviewQueue.new(tenant: "", adapter: @adapter)
    end
  end

  test "nil tenant raises MissingTenantContextError even when ambient tenant is set" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::DeferredReviewQueue.new(tenant: nil, adapter: @adapter)
    end
  end

  test "conflicting ambient tenant raises CrossTenantAccessError on produce" do
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    service = queue_service
    assert_raises(Corvid::CrossTenantAccessError) { service.produce }
  end

  test "tenant and facility readers return constructor values" do
    service = Corvid::DeferredReviewQueue.new(tenant: TENANT, facility: FACILITY, adapter: @adapter)
    assert_equal TENANT, service.tenant
    assert_equal FACILITY, service.facility
  end

  # -- issue: freed funds, highest priority first ----------------------------

  test "freed balance lists higher medical priority before lower when both fit individually" do
    with_tenant(TENANT) do
      high_cost = create_deferred_referral(
        referral_identifier: "rf_drvq_pri2",
        medical_priority: 2,
        estimated_cost_dollars: "900.00"
      )
      low_cost = create_deferred_referral(
        referral_identifier: "rf_drvq_pri1",
        medical_priority: 1,
        estimated_cost_dollars: "700.00"
      )
      @adapter = SummaryAdapter.new(default_produced_summary(remaining: 1000.0))

      result = queue_service.produce

      assert_equal :produced, result.status
      assert_equal BigDecimal("1000"), result.balance
      assert_equal 2, result.entries.size
      assert_equal low_cost.id, result.entries[0].referral.id
      assert_equal high_cost.id, result.entries[1].referral.id
      assert_equal 1, result.entries[0].medical_priority
      assert_equal 2, result.entries[1].medical_priority
    end
  end

  test "produce never changes referral status" do
    with_tenant(TENANT) do
      referral = create_deferred_referral(
        referral_identifier: "rf_drvq_status",
        medical_priority: 1,
        estimated_cost_dollars: "100.00"
      )
      before = referral.reload.attributes.slice("status", "authorization_number", "medical_priority")
      det_count_before = Corvid::Determination.unscoped.count

      queue_service.produce

      after = referral.reload.attributes.slice("status", "authorization_number", "medical_priority")
      assert_equal before, after
      assert_equal "deferred", referral.status
      assert_equal det_count_before, Corvid::Determination.unscoped.count
    end
  end

  test "missing medical priority is listed last with reason priority_not_recorded" do
    with_tenant(TENANT) do
      with_priority = create_deferred_referral(
        referral_identifier: "rf_drvq_has_pri",
        medical_priority: 1,
        estimated_cost_dollars: "50.00"
      )
      without_priority = create_deferred_referral(
        referral_identifier: "rf_drvq_no_pri",
        medical_priority: nil,
        estimated_cost_dollars: "50.00"
      )

      result = queue_service.produce

      assert_equal without_priority.id, result.entries.last.referral.id
      assert_equal "priority_not_recorded", result.entries.last.reason
      assert_nil result.entries.first.reason
      assert_equal with_priority.id, result.entries.first.referral.id
    end
  end

  # -- balance_unknown -------------------------------------------------------

  test "produce returns balance_unknown when adapter summary is nil" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_nil", medical_priority: 1, estimated_cost_dollars: "1.00")
      @adapter = SummaryAdapter.new(nil)

      result = queue_service.produce

      assert_equal :balance_unknown, result.status
      assert_nil result.balance
      assert_empty result.entries
      assert_empty result.not_assessed
    end
  end

  test "produce returns balance_unknown when remaining is missing" do
    with_tenant(TENANT) do
      @adapter = SummaryAdapter.new(total_budget: 100_000.0)

      result = queue_service.produce

      assert_equal :balance_unknown, result.status
      assert_nil result.balance
      assert_empty result.entries
    end
  end

  test "produce returns balance_unknown when total is not positive" do
    with_tenant(TENANT) do
      @adapter = SummaryAdapter.new(total_budget: 0.0, remaining: 500.0)

      result = queue_service.produce

      assert_equal :balance_unknown, result.status
    end
  end

  test "produce accepts total under the total key when total_budget is absent" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_totalkey", medical_priority: 1, estimated_cost_dollars: "5.00")
      @adapter = SummaryAdapter.new(total: 50_000.0, remaining: 10_000.0)

      result = queue_service.produce

      assert_equal :produced, result.status
      assert_equal 1, result.entries.size
    end
  end

  test "produce returns balance_unknown when remaining is non-finite" do
    with_tenant(TENANT) do
      @adapter = SummaryAdapter.new(total_budget: 100_000.0, remaining: Float::NAN)

      assert_equal :balance_unknown, queue_service.produce.status
    end
  end

  test "produce returns balance_unknown when adapter raises UnsupportedOperation" do
    with_tenant(TENANT) do
      raising = Class.new(SummaryAdapter) do
        def get_budget_summary(facility_identifier: nil)
          raise Corvid::Adapters::UnsupportedOperation.new(
            "budget unavailable", port: :budget, operation: :get_budget_summary
          )
        end
      end
      @adapter = raising.new(default_produced_summary)

      result = queue_service.produce

      assert_equal :balance_unknown, result.status
      assert_empty result.entries
    end
  end

  test "known zero balance is produced with no entries" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_zero", medical_priority: 1, estimated_cost_dollars: "1.00")
      @adapter = SummaryAdapter.new(default_produced_summary(remaining: 0.0))

      result = queue_service.produce

      assert_equal :produced, result.status
      assert_equal BigDecimal("0"), result.balance
      assert_empty result.entries
    end
  end

  # -- candidates: individual cost comparison --------------------------------

  test "each deferred referral is assessed against balance individually not cumulatively" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_a", medical_priority: 1, estimated_cost_dollars: "600.00")
      create_deferred_referral(referral_identifier: "rf_drvq_b", medical_priority: 2, estimated_cost_dollars: "600.00")
      @adapter = SummaryAdapter.new(default_produced_summary(remaining: 700.0))

      result = queue_service.produce

      assert_equal 2, result.entries.size
    end
  end

  test "referral at exactly remaining balance is listed" do
    with_tenant(TENANT) do
      referral = create_deferred_referral(
        referral_identifier: "rf_drvq_exact",
        medical_priority: 1,
        estimated_cost_cents: 70_000,
        estimated_cost_dollars: nil
      )
      @adapter = SummaryAdapter.new(default_produced_summary(remaining: 700.0))

      result = queue_service.produce

      assert_equal [ referral.id ], result.entries.map { |e| e.referral.id }
    end
  end

  test "referral one cent over remaining balance is excluded" do
    with_tenant(TENANT) do
      create_deferred_referral(
        referral_identifier: "rf_drvq_over",
        medical_priority: 1,
        estimated_cost_cents: 70_001
      )
      @adapter = SummaryAdapter.new(default_produced_summary(remaining: 700.0))

      result = queue_service.produce

      assert_empty result.entries
    end
  end

  test "float remaining compares exactly to the cent against decimal cost" do
    with_tenant(TENANT) do
      referral = create_deferred_referral(
        referral_identifier: "rf_drvq_float",
        medical_priority: 1,
        estimated_cost_cents: 30
      )
      @adapter = SummaryAdapter.new(default_produced_summary(remaining: 0.1 + 0.2))

      result = queue_service.produce

      assert_equal [ referral.id ], result.entries.map { |e| e.referral.id }
    end
  end

  # -- ordering: deferred_at and referral id ---------------------------------

  test "within the same priority deferred_at ascending then referral id" do
    with_tenant(TENANT) do
      older = create_deferred_referral(
        referral_identifier: "rf_drvq_old",
        medical_priority: 1,
        estimated_cost_dollars: "10.00",
        deferred_at: 3.days.ago
      )
      newer = create_deferred_referral(
        referral_identifier: "rf_drvq_new",
        medical_priority: 1,
        estimated_cost_dollars: "10.00",
        deferred_at: 1.day.ago
      )
      no_det = create_deferred_referral(
        referral_identifier: "rf_drvq_nodet",
        medical_priority: 1,
        estimated_cost_dollars: "10.00",
        skip_deferred_determination: true
      )

      result = queue_service.produce

      ids = result.entries.map { |e| e.referral.id }
      assert_equal [ older.id, newer.id, no_det.id ], ids
      assert_nil result.entries.last.deferred_at
    end
  end

  test "medical priority below 1 is treated as not recorded and sorts last among entries" do
    with_tenant(TENANT) do
      valid = create_deferred_referral(
        referral_identifier: "rf_drvq_valid_pri",
        medical_priority: 1,
        estimated_cost_dollars: "10.00"
      )
      invalid = create_deferred_referral(
        referral_identifier: "rf_drvq_zero_pri",
        medical_priority: 0,
        estimated_cost_dollars: "10.00"
      )

      result = queue_service.produce

      assert_equal valid.id, result.entries.first.referral.id
      assert_equal invalid.id, result.entries.last.referral.id
      assert_equal "priority_not_recorded", result.entries.last.reason
    end
  end

  # -- not_assessed ----------------------------------------------------------

  test "not_assessed includes cost_not_recorded when estimated cost is zero" do
    with_tenant(TENANT) do
      referral = create_deferred_referral(
        referral_identifier: "rf_drvq_zerocost",
        medical_priority: 1,
        estimated_cost_cents: 0
      )

      result = queue_service.produce

      item = result.not_assessed.find { |na| na.referral.id == referral.id }
      assert_equal "cost_not_recorded", item.reason
    end
  end

  test "not_assessed includes cost_not_recorded when estimated cost is nil" do
    with_tenant(TENANT) do
      referral = create_deferred_referral(
        referral_identifier: "rf_drvq_nocost",
        medical_priority: 1,
        estimated_cost_cents: nil
      )

      result = queue_service.produce

      item = result.not_assessed.find { |na| na.referral.id == referral.id }
      assert item
      assert_equal "cost_not_recorded", item.reason
      assert_empty result.entries
    end
  end

  test "not_assessed includes currency_not_comparable for non-USD deferred referrals" do
    with_tenant(TENANT) do
      referral = create_deferred_referral(
        referral_identifier: "rf_drvq_cad",
        medical_priority: 1,
        estimated_cost_dollars: "10.00",
        currency_iso: "CAD"
      )

      result = queue_service.produce

      item = result.not_assessed.find { |na| na.referral.id == referral.id }
      assert_equal "currency_not_comparable", item.reason
    end
  end

  # -- offers ----------------------------------------------------------------

  test "produce persists an offer for each listed referral" do
    with_tenant(TENANT) do
      referral = create_deferred_referral(
        referral_identifier: "rf_drvq_offer",
        medical_priority: 1,
        estimated_cost_dollars: "25.00"
      )

      result = queue_service.produce
      entry = result.entries.sole

      offer = entry.offer
      assert_instance_of Corvid::DeferredReviewOffer, offer
      assert offer.persisted?
      assert_equal TENANT, offer.tenant_identifier
      assert_equal FACILITY, offer.facility_identifier
      assert_equal referral.id, offer.prc_referral_id
      assert offer.offered_at.present?
      assert_equal referral.estimated_cost_cents, offer.estimated_cost_cents
    end
  end

  test "second produce reuses offer when latest has no outcome" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_reuse", medical_priority: 1, estimated_cost_dollars: "10.00")
      service = queue_service

      first = service.produce
      second = service.produce

      assert_equal first.entries.sole.offer.id, second.entries.sole.offer.id
      assert_equal 1, Corvid::DeferredReviewOffer.unscoped.count
    end
  end

  test "after outcome the next produce creates a new offer with previous_outcome" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_reoffer", medical_priority: 1, estimated_cost_dollars: "10.00")
      service = queue_service

      first_offer = service.produce.entries.sole.offer
      service.record_outcome!(first_offer, outcome: "keep_deferred", decided_by_identifier: STAFF)

      second = service.produce
      refute_equal first_offer.id, second.entries.sole.offer.id
      assert_equal "keep_deferred", second.entries.sole.previous_outcome
    end
  end

  test "persisted deferred review outcome cannot be updated or destroyed" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_outimm", medical_priority: 1, estimated_cost_dollars: "10.00")
      offer = queue_service.produce.entries.sole.offer
      queue_service.record_outcome!(offer, outcome: "keep_deferred", decided_by_identifier: STAFF)
      outcome = Corvid::DeferredReviewOutcome.unscoped.find_by!(deferred_review_offer_id: offer.id)

      assert refused? { outcome.update(outcome: "reauthorize") }
      assert refused? { outcome.destroy }
    end
  end

  test "persisted offer cannot be updated or destroyed" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_imm", medical_priority: 1, estimated_cost_dollars: "10.00")
      offer = queue_service.produce.entries.sole.offer

      assert refused? { offer.update(balance_cents: 1) }
      assert refused? { offer.destroy }
    end
  end

  # -- record_outcome! -------------------------------------------------------

  test "record_outcome! persists outcome without changing referral status" do
    with_tenant(TENANT) do
      referral = create_deferred_referral(
        referral_identifier: "rf_drvq_outcome",
        medical_priority: 1,
        estimated_cost_dollars: "10.00"
      )
      offer = queue_service.produce.entries.sole.offer

      queue_service.record_outcome!(offer, outcome: "reauthorize", decided_by_identifier: STAFF)

      assert_equal "deferred", referral.reload.status
      outcome = Corvid::DeferredReviewOutcome.unscoped.find_by(deferred_review_offer_id: offer.id)
      assert outcome
      assert_equal "reauthorize", outcome.outcome
      assert_equal STAFF, outcome.decided_by_identifier
      assert outcome.decided_at.present?
    end
  end

  test "record_outcome! refuses blank decider" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_nodec", medical_priority: 1, estimated_cost_dollars: "10.00")
      offer = queue_service.produce.entries.sole.offer

      assert_raises(ActiveRecord::RecordInvalid) do
        queue_service.record_outcome!(offer, outcome: "reauthorize", decided_by_identifier: "")
      end
    end
  end

  test "record_outcome! refuses invalid outcome token" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_badout", medical_priority: 1, estimated_cost_dollars: "10.00")
      offer = queue_service.produce.entries.sole.offer

      assert_raises(ActiveRecord::RecordInvalid) do
        queue_service.record_outcome!(offer, outcome: "authorized", decided_by_identifier: STAFF)
      end
    end
  end

  test "record_outcome! refuses a second outcome on the same offer" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_dup", medical_priority: 1, estimated_cost_dollars: "10.00")
      offer = queue_service.produce.entries.sole.offer
      queue_service.record_outcome!(offer, outcome: "keep_deferred", decided_by_identifier: STAFF)

      assert_raises(ActiveRecord::RecordInvalid) do
        queue_service.record_outcome!(offer, outcome: "reauthorize", decided_by_identifier: STAFF)
      end
    end
  end

  test "record_outcome! raises CrossTenantAccessError for offer from another facility" do
    offer = nil
    with_tenant(TENANT) do
      create_deferred_referral(
        referral_identifier: "rf_drvq_xfac",
        medical_priority: 1,
        estimated_cost_dollars: "10.00",
        facility: OTHER_FACILITY
      )
      offer = Corvid::DeferredReviewQueue.new(tenant: TENANT, facility: OTHER_FACILITY, adapter: @adapter).produce.entries.sole.offer
    end

    service = Corvid::DeferredReviewQueue.new(tenant: TENANT, facility: FACILITY, adapter: @adapter)
    assert_raises(Corvid::CrossTenantAccessError) do
      service.record_outcome!(offer, outcome: "keep_deferred", decided_by_identifier: STAFF)
    end
  end

  test "record_outcome! raises CrossTenantAccessError for offer from another tenant" do
    offer = nil
    with_tenant(OTHER_TENANT) do
      create_deferred_referral(
        referral_identifier: "rf_drvq_xtenant",
        medical_priority: 1,
        estimated_cost_dollars: "10.00",
        facility: OTHER_FACILITY
      )
      offer = Corvid::DeferredReviewQueue.new(tenant: OTHER_TENANT, facility: OTHER_FACILITY, adapter: @adapter).produce.entries.sole.offer
    end

    service = Corvid::DeferredReviewQueue.new(tenant: TENANT, facility: FACILITY, adapter: @adapter)
    assert_raises(Corvid::CrossTenantAccessError) do
      service.record_outcome!(offer, outcome: "keep_deferred", decided_by_identifier: STAFF)
    end
  end

  test "record_outcome! raises NotDeferredError when referral is no longer deferred" do
    with_tenant(TENANT) do
      referral = create_deferred_referral(
        referral_identifier: "rf_drvq_notdef",
        medical_priority: 1,
        estimated_cost_dollars: "10.00"
      )
      offer = queue_service.produce.entries.sole.offer
      referral.update_column(:status, "authorized")

      error = assert_raises(Corvid::DeferredReviewQueue::NotDeferredError) do
        queue_service.record_outcome!(offer, outcome: "keep_deferred", decided_by_identifier: STAFF)
      end
      assert_match(/deferred/i, error.message)
    end
  end

  test "record_outcome! does not create a determination" do
    with_tenant(TENANT) do
      create_deferred_referral(referral_identifier: "rf_drvq_nodet2", medical_priority: 1, estimated_cost_dollars: "10.00")
      before = Corvid::Determination.unscoped.count
      offer = queue_service.produce.entries.sole.offer

      queue_service.record_outcome!(offer, outcome: "reauthorize", decided_by_identifier: STAFF)

      assert_equal before, Corvid::Determination.unscoped.count
    end
  end

  # -- facility scoping ------------------------------------------------------

  test "produce reads budget summary for the service facility" do
    with_tenant(TENANT) do
      queue_service.produce
      assert_equal [ FACILITY ], @adapter.facility_identifiers_requested
    end
  end

  test "facility-scoped produce lists only deferred referrals for that facility" do
    with_tenant(TENANT) do
      in_facility = create_deferred_referral(
        referral_identifier: "rf_drvq_in",
        medical_priority: 1,
        estimated_cost_dollars: "10.00",
        facility: FACILITY
      )
      create_deferred_referral(
        referral_identifier: "rf_drvq_out",
        medical_priority: 1,
        estimated_cost_dollars: "10.00",
        facility: OTHER_FACILITY
      )

      result = queue_service.produce

      assert_equal [ in_facility.id ], result.entries.map { |e| e.referral.id }
    end
  end

  test "without a facility the tenant-wide budget covers every facility's deferred referrals" do
    with_tenant(TENANT) do
      rows = [ FACILITY, OTHER_FACILITY, nil ].map.with_index do |facility, i|
        create_deferred_referral(referral_identifier: "rf_drvq_wide#{i}", medical_priority: 1,
          estimated_cost_dollars: "10.00", facility: facility)
      end

      result = Corvid::DeferredReviewQueue.new(tenant: TENANT, adapter: @adapter).produce

      assert_equal rows.map(&:id).sort, result.entries.map { |e| e.referral.id }.sort
      assert_equal [ nil ], @adapter.facility_identifiers_requested
    end
  end

  private

  def queue_service
    Corvid::DeferredReviewQueue.new(tenant: TENANT, facility: FACILITY, adapter: @adapter)
  end

  def default_produced_summary(remaining: 10_000.0)
    { total_budget: 1_000_000.0, obligated: 990_000.0, remaining: remaining }
  end

  def create_deferred_referral(
    referral_identifier:,
    medical_priority:,
    estimated_cost_dollars: nil,
    estimated_cost_cents: nil,
    currency_iso: "USD",
    facility: FACILITY,
    deferred_at: Time.current,
    skip_deferred_determination: false
  )
    kase = Corvid::Case.create!(
      patient_identifier: "pt_#{referral_identifier}",
      facility_identifier: facility
    )
    attrs = {
      case: kase,
      referral_identifier: referral_identifier,
      facility_identifier: facility,
      status: "deferred",
      medical_priority: medical_priority,
      currency_iso: currency_iso
    }
    if estimated_cost_cents
      attrs[:estimated_cost_cents] = estimated_cost_cents
    elsif estimated_cost_dollars
      attrs[:estimated_cost] = BigDecimal(estimated_cost_dollars.to_s)
    end
    referral = Corvid::PrcReferral.create!(**attrs)
    unless skip_deferred_determination
      Corvid::Determination.create!(
        determinable: referral,
        decision_method: "staff_review",
        outcome: "deferred",
        determined_by_identifier: STAFF,
        determined_at: deferred_at
      )
    end
    referral
  end
end
