# frozen_string_literal: true

require "test_helper"

module Corvid
  # Concurrent record_authorized_usage! must serialize on the row lock (issue #211).
  class PrcReferralAuthorizationUsageConcurrencyTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    TENANT = "tnt_authscope"
    FACILITY = "fac_authscope"
    setup do
      @created_referral_ids = []
      Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
    end

    teardown do
      delete_created_referrals!
    end

    test "only one concurrent unit draw succeeds when authorized_units is one" do
      referral = nil
      with_tenant(TENANT) do
        referral = create_concurrent_referral!(
          authorized_units: 1,
          used_units: 0,
          authorized_amount_cents: nil,
          used_amount_cents: 0
        )
      end
      referral_id = referral.id

      loaded = Queue.new
      go = Queue.new
      outcomes = Queue.new

      threads = Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Corvid::TenantContext.with_tenant(TENANT) do
              row = PrcReferral.find(referral_id)
              loaded << true
              go.pop
              row.record_authorized_usage!(units: 1)
              outcomes << :ok
            rescue PrcReferral::AuthorizationUsageRefused => e
              outcomes << e.reason
            end
          end
        end
      end

      2.times { loaded.pop }
      2.times { go << true }
      threads.each(&:join)

      results = 2.times.map { outcomes.pop }
      assert_equal 1, results.count(:ok)
      assert_equal 1, results.count(:insufficient_units)

      with_tenant(TENANT) do
        assert_equal 1, PrcReferral.find(referral_id).used_units
      end
    end

    test "only one concurrent amount draw succeeds when cap allows a single draw" do
      referral = nil
      with_tenant(TENANT) do
        referral = create_concurrent_referral!(
          authorized_units: nil,
          used_units: 0,
          authorized_amount_cents: 10_000,
          used_amount_cents: 0
        )
      end
      referral_id = referral.id
      draw = Money.from_cents(6_000, referral.currency_iso)

      loaded = Queue.new
      go = Queue.new
      outcomes = Queue.new

      threads = Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Corvid::TenantContext.with_tenant(TENANT) do
              row = PrcReferral.find(referral_id)
              loaded << true
              go.pop
              row.record_authorized_usage!(units: 0, amount: draw)
              outcomes << :ok
            rescue PrcReferral::AuthorizationUsageRefused => e
              outcomes << e.reason
            end
          end
        end
      end

      2.times { loaded.pop }
      2.times { go << true }
      threads.each(&:join)

      results = 2.times.map { outcomes.pop }
      assert_equal 1, results.count(:ok)
      assert_equal 1, results.count(:insufficient_amount)

      with_tenant(TENANT) do
        assert_equal 6_000, PrcReferral.find(referral_id).used_amount_cents
      end
    end

    private

    def create_concurrent_referral!(**scope_attrs)
      referral = authorized_referral_with_scope!(**scope_attrs)
      @created_referral_ids << referral.id
      referral
    end

    def authorized_referral_with_scope!(**scope_attrs)
      referral = referral_in(:authorized)
      defaults = {
        authorized_from: Date.current - 1,
        authorized_through: Date.current + 30,
        authorization_type: "concurrent"
      }
      referral.assign_attributes(defaults.merge(scope_attrs))
      referral.save!
      assert_equal "authorized", referral.status
      referral
    end

    def delete_created_referrals!
      ids = @created_referral_ids
      return if ids.blank?

      Corvid::Task.unscoped.where(taskable_type: "Corvid::PrcReferral", taskable_id: ids).delete_all
      Corvid::CommitteeReview.unscoped.where(prc_referral_id: ids).delete_all
      Corvid::AlternateResourceCheck.unscoped.where(prc_referral_id: ids).delete_all
      Corvid::EligibilityChecklist.unscoped.where(prc_referral_id: ids).delete_all
      Corvid::ReferralStatusSync.unscoped.where(prc_referral_id: ids).delete_all
      case_ids = Corvid::PrcReferral.unscoped.where(id: ids).pluck(:case_id)
      Corvid::PrcReferral.unscoped.where(id: ids).delete_all
      Corvid::Case.unscoped.where(id: case_ids).delete_all
      @created_referral_ids = []
    end

    def create_referral
      kase = Case.create!(patient_identifier: "pt_authscope_cc", facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "ref-authscope-cc-#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY,
        estimated_cost: 5_000
      )
    end

    def referral_in(target)
      r = create_referral
      seed_adapter(r)
      r.submit!
      r.begin_eligibility_review!
      complete_non_approval_checklist!(r)
      r.request_management_approval!
      r.pending_approval_by = "pr_mgr_cc"
      r.approve_management!
      exhaust_alternate_resources!(r)
      r.verify_alternate_resources!
      exhaust_alternate_resources!(r)
      r.complete_priority_assignment!
      r
    end

    def complete_non_approval_checklist!(referral)
      checklist = referral.eligibility_checklist || referral.create_eligibility_checklist!(
        tenant_identifier: referral.tenant_identifier,
        facility_identifier: referral.facility_identifier
      )

      checklist.verify_item!(:application_complete, by: "clerk_cc")
      checklist.verify_item!(:identity_verified, source: "manual")
      checklist.verify_item!(:insurance_verified, source: "manual")
      checklist.verify_item!(:residency_verified, source: "manual")
      checklist.verify_item!(:enrollment_verified, source: "manual")
      checklist.verify_item!(:clinical_necessity_documented, source: "manual")
    end

    def seed_adapter(referral)
      Corvid.adapter.add_referral(
        referral.referral_identifier,
        patient_identifier: "pt_authscope_cc",
        status: "pending",
        estimated_cost: 5_000,
        emergent: false,
        urgent: false,
        chs_approval_status: "P",
        service_requested: "TEST"
      )
    end
  end
end
