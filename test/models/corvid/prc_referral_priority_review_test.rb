# frozen_string_literal: true

require "test_helper"
require_relative "../../support/alternate_resource_check_builders"

module Corvid
  class PrcReferralPriorityReviewTest < ActiveSupport::TestCase
    include AlternateResourceCheckBuilders

    TENANT = "tnt_pri_rev"
    OTHER_TENANT = "tnt_pri_rev_other"
    FACILITY = "fac_pri_rev"
    PATIENT = "pt_pri_rev_001"
    REVIEWER = "usr_reviewer"
    REVIEW_TIME = Time.zone.local(2001, 3, 17, 12, 0, 0)
    RATIONALE_TEXT = "SYNTHETIC_PRIORITY_REVIEW_RATIONALE_ALPHA"
    VAULT_TOKEN = "nt_priority_review_001"
    BLOCKER = "medical priority not reviewed"

    BLANK_STRINGS = {
      "empty" => "", "spaces" => "   ", "tab_newline" => "\t\n",
      "nbsp" => "\u00A0",
      "ideographic_space" => "\u3000",
      "zero_width_space" => "\u200B"
    }.freeze
    NON_STRING_VALUES = {
      "false" => false, "empty_array" => [], "integer" => 42
    }.freeze
    INVALID_REVIEWERS = BLANK_STRINGS.merge(NON_STRING_VALUES).freeze
    INVALID_RATIONALES = INVALID_REVIEWERS
    INVALID_PRIORITIES = {
      "nil" => nil, "zero" => 0, "four" => 4, "string_two" => "2"
    }.freeze

    REVIEW_COLUMNS = %i[
      priority_reviewed_by_identifier
      priority_reviewed_at
      reviewed_medical_priority
      priority_review_rationale_token
    ].freeze

    REVIEW_REFUSED_MESSAGES = {
      tenant_mismatch: "no current tenant matches the referral",
      unsaved_changes: "referral has unsaved changes",
      invalid_priority: "priority must be 1, 2 or 3",
      missing_reviewer: "reviewer is missing",
      missing_rationale: "rationale is missing",
      status_not_reviewable: "referral status does not accept a review"
    }.freeze

    LEAKY_REVIEWER = "usr_pri_rev_leak_reviewer"
    LEAKY_RATIONALE = "SYNTHETIC_PRI_REV_LEAK_RATIONALE"

    class RecordingVaultTextGateway
      attr_reader :calls

      def initialize(store_token: VAULT_TOKEN, raise_on_store: nil)
        @calls = []
        @store_token = store_token
        @raise_on_store = raise_on_store
      end

      def store(case_token:, kind:, text:)
        @calls << [ :store, case_token, kind, text ]
        raise @raise_on_store if @raise_on_store

        @store_token
      end

      def fetch(_token)
        nil
      end

      def dereference(_token)
        nil
      end
    end

    setup do
      Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
      @recording_vault = RecordingVaultTextGateway.new
    end

    # -- acceptance: automatic priority alone does not authorize ---------------

    test "automatic priority alone blocks complete_priority_assignment and authorize" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_automatic_urgent

        refute priority_review_current?(referral)
        refute referral.may_complete_priority_assignment?
        refute referral.may_authorize?
        assert_raises(AASM::InvalidTransition) { referral.complete_priority_assignment! }
        assert_raises(AASM::InvalidTransition) { referral.authorize! }

        assert_includes referral.authorization_blockers, BLOCKER
        assert_includes referral.committee_approval_blockers, BLOCKER
        assert_equal "priority_assignment", referral.status
      end
    end

    # -- acceptance: confirm priority 2 with rationale ---------------------------

    test "review records reviewer time priority token and allows authorization" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          travel_to(REVIEW_TIME) do
            referral = referral_in_priority_assignment_automatic_urgent

            assert MedicalPriorityService.review(
              referral,
              priority: 2,
              reviewer: REVIEWER,
              rationale: RATIONALE_TEXT
            )

            referral.reload
            assert_equal 2, referral.medical_priority
            assert_equal 2, referral.automatic_medical_priority
            assert_equal 2, referral.reviewed_medical_priority
            assert_equal REVIEWER, referral.priority_reviewed_by_identifier
            assert_equal REVIEW_TIME, referral.priority_reviewed_at
            assert_equal VAULT_TOKEN, referral.priority_review_rationale_token

            assert_equal 1, @recording_vault.calls.size
            _op, case_token, kind, text = @recording_vault.calls.first
            assert_equal referral.case_id.to_s, case_token
            assert_equal :priority_review_rationale, kind
            assert_equal RATIONALE_TEXT, text

            referral.update!(flagged_for_review: false, estimated_cost: 5_000)
            assert referral.may_complete_priority_assignment?
            assert referral.complete_priority_assignment!
            assert_equal "authorized", referral.status
          end
        end
      end
    end

    # -- acceptance: reviewer sets priority 3 keeps automatic 2 ----------------

    test "review at priority 3 records 3 and retains automatic priority 2" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          travel_to(REVIEW_TIME) do
            referral = referral_in_priority_assignment_automatic_urgent

            assert MedicalPriorityService.review(
              referral,
              priority: 3,
              reviewer: REVIEWER,
              rationale: RATIONALE_TEXT
            )

            referral.reload
            assert_equal 3, referral.medical_priority
            assert_equal 2, referral.automatic_medical_priority
            assert_equal 3, referral.reviewed_medical_priority
          end
        end
      end
    end

    # -- acceptance: rationale required ----------------------------------------

    test "review without rationale is refused and writes nothing" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          snapshot = review_snapshot(referral)

          error = assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(referral, priority: 2, reviewer: REVIEWER, rationale: nil)
          end
          assert_kind_of ArgumentError, error
          referral.reload
          assert_equal snapshot, review_snapshot(referral)
          assert_empty @recording_vault.calls
        end
      end
    end

    # -- assign sets automatic_medical_priority --------------------------------

    test "assign sets automatic_medical_priority alongside medical_priority" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_without_assign
        seed_urgent_service_request(referral)

        assert_equal 2, MedicalPriorityService.assign(referral)
        referral.reload
        assert_equal 2, referral.medical_priority
        assert_equal 2, referral.automatic_medical_priority
      end
    end

    # -- transitions from committee_review require review ----------------------

    test "authorize from committee_review without review raises InvalidTransition" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_automatic_urgent
        referral.update!(status: "committee_review", estimated_cost: 75_000)
        exhaust_alternate_resources!(referral)

        refute referral.may_authorize?
        assert_raises(AASM::InvalidTransition) { referral.authorize! }
        assert_includes referral.authorization_blockers, BLOCKER
      end
    end

    test "complete_priority_assignment to committee_review without review raises InvalidTransition" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_automatic_urgent
        referral.update!(flagged_for_review: true, estimated_cost: 5_000)

        refute referral.may_complete_priority_assignment?
        assert_raises(AASM::InvalidTransition) { referral.complete_priority_assignment! }
      end
    end

    # -- review current only while medical_priority matches reviewed ------------

    test "review invalidated when assign changes medical priority from urgency" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          assert priority_review_current?(referral)

          stub_routine_service_request(referral)
          MedicalPriorityService.assign(referral)
          referral.reload
          assert_equal 3, referral.medical_priority
          assert_equal 3, referral.automatic_medical_priority
          refute priority_review_current?(referral)
          refute referral.may_complete_priority_assignment?
          assert_includes referral.authorization_blockers, BLOCKER
        end
      end
    end

    test "review invalidated when EHR cache refresh changes medical priority" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          assert priority_review_current?(referral)

          Corvid.adapter.add_referral(
            referral.referral_identifier,
            patient_identifier: PATIENT,
            status: "pending",
            estimated_cost: 5_000,
            emergent: false,
            urgent: false,
            medical_priority_level: 3,
            chs_approval_status: "P",
            service_requested: "TEST"
          )
          referral.refresh_medical_priority_from_rcis!
          referral.reload
          assert_equal 3, referral.medical_priority
          refute priority_review_current?(referral)
          assert_includes referral.authorization_blockers, BLOCKER
        end
      end
    end

    test "review invalidated when medical priority changes in memory only" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          assert priority_review_current?(referral)

          referral.medical_priority = 1
          refute priority_review_current?(referral)
          refute referral.may_complete_priority_assignment?
        end
      end
    end

    # -- stale in-memory instances vs database row -------------------------------

    test "stale instance refuses transitions when DB medical priority diverges from review" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload

          fresh = PrcReferral.find(referral.id)
          stale = PrcReferral.find(referral.id)
          committee_stale = PrcReferral.find(referral.id)
          fresh.update_columns(medical_priority: 1)
          assert_equal 2, stale.medical_priority
          assert_equal 2, stale.reviewed_medical_priority
          assert priority_review_current?(stale)

          stale.update!(flagged_for_review: false, estimated_cost: 5_000)
          exhaust_alternate_resources!(stale)
          assert_raises(AASM::InvalidTransition) { stale.complete_priority_assignment! }

          assert_equal 2, committee_stale.medical_priority
          fresh.update_columns(status: "committee_review")
          fresh.update!(estimated_cost: 75_000)
          exhaust_alternate_resources!(committee_stale)
          committee_stale.assign_attributes(status: "committee_review", estimated_cost: 75_000)
          assert_raises(AASM::InvalidTransition) { committee_stale.authorize! }
        end
      end
    end

    test "review refused on stale instance when DB status is already authorized" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          stale = PrcReferral.find(referral.id)
          fresh = PrcReferral.find(referral.id)
          snapshot = review_snapshot(fresh)

          fresh.update!(flagged_for_review: false, estimated_cost: 5_000)
          exhaust_alternate_resources!(fresh)
          fresh.complete_priority_assignment!
          assert_equal "authorized", PrcReferral.find(referral.id).status
          assert_equal "priority_assignment", stale.status

          vault_calls_before = @recording_vault.calls.size
          assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(
              stale,
              priority: 3,
              reviewer: REVIEWER,
              rationale: RATIONALE_TEXT
            )
          end
          assert_equal snapshot, review_snapshot(PrcReferral.find(referral.id))
          assert_equal vault_calls_before, @recording_vault.calls.size
        end
      end
    end

    test "review refused on stale instance when DB status is already denied" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          stale = PrcReferral.find(referral.id)
          snapshot = review_snapshot(stale)

          fresh = PrcReferral.find(referral.id)
          assert fresh.mark_denied!
          assert_equal "denied", PrcReferral.find(referral.id).status
          assert_equal "priority_assignment", stale.status

          assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(
              stale,
              priority: 2,
              reviewer: REVIEWER,
              rationale: RATIONALE_TEXT
            )
          end
          assert_equal snapshot, review_snapshot(PrcReferral.find(referral.id))
          assert_empty @recording_vault.calls
        end
      end
    end

    # -- partial review columns never count ------------------------------------

    test "partial review columns never satisfy authorization guards" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_automatic_urgent
        base = {
          priority_reviewed_by_identifier: REVIEWER,
          priority_reviewed_at: REVIEW_TIME,
          reviewed_medical_priority: 2,
          priority_review_rationale_token: VAULT_TOKEN
        }

        REVIEW_COLUMNS.each do |column|
          attrs = base.merge(column => nil)
          referral.update_columns(attrs)
          referral.reload
          refute priority_review_current?(referral)
          refute referral.may_complete_priority_assignment?
        end
      end
    end

    # -- invalid reviewer and rationale ----------------------------------------

    INVALID_REVIEWERS.each do |label, value|
      test "review refuses #{label} reviewer and writes nothing" do
        with_vault(@recording_vault) do
          with_tenant(TENANT) do
            referral = referral_in_priority_assignment_automatic_urgent
            snapshot = review_snapshot(referral)

            assert_raises(MedicalPriorityService::ReviewRefused) do
              MedicalPriorityService.review(
                referral,
                priority: 2,
                reviewer: value,
                rationale: RATIONALE_TEXT
              )
            end
            referral.reload
            assert_equal snapshot, review_snapshot(referral)
            assert_empty @recording_vault.calls
          end
        end
      end
    end

    INVALID_RATIONALES.each do |label, value|
      test "review refuses #{label} rationale and writes nothing" do
        with_vault(@recording_vault) do
          with_tenant(TENANT) do
            referral = referral_in_priority_assignment_automatic_urgent
            snapshot = review_snapshot(referral)

            assert_raises(MedicalPriorityService::ReviewRefused) do
              MedicalPriorityService.review(
                referral,
                priority: 2,
                reviewer: REVIEWER,
                rationale: value
              )
            end
            referral.reload
            assert_equal snapshot, review_snapshot(referral)
            assert_empty @recording_vault.calls
          end
        end
      end
    end

    # -- invalid priority ------------------------------------------------------

    INVALID_PRIORITIES.each do |label, value|
      test "review refuses priority #{label}" do
        with_vault(@recording_vault) do
          with_tenant(TENANT) do
            referral = referral_in_priority_assignment_automatic_urgent
            snapshot = review_snapshot(referral)

            assert_raises(MedicalPriorityService::ReviewRefused) do
              MedicalPriorityService.review(
                referral,
                priority: value,
                reviewer: REVIEWER,
                rationale: RATIONALE_TEXT
              )
            end
            referral.reload
            assert_equal snapshot, review_snapshot(referral)
            assert_empty @recording_vault.calls
          end
        end
      end
    end

    # -- state and tenant guards -----------------------------------------------

    test "review refused on instance with unsaved changes writes nothing" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          snapshot = review_snapshot(referral)
          referral.current_activity = "SYNTHETIC_UNSAVED_ACTIVITY"

          assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(
              referral,
              priority: 2,
              reviewer: REVIEWER,
              rationale: RATIONALE_TEXT
            )
          end
          referral.reload
          assert_equal snapshot, review_snapshot(referral)
          assert_empty @recording_vault.calls
        end
      end
    end

    test "review does not reload the caller referral instance" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          referral.case
          assert referral.association(:case).loaded?

          assert MedicalPriorityService.review(
            referral,
            priority: 2,
            reviewer: REVIEWER,
            rationale: RATIONALE_TEXT
          )
          assert referral.association(:case).loaded?
        end
      end
    end

    test "review refused outside priority_assignment and committee_review" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          draft = create_referral_record
          assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(draft, priority: 2, reviewer: REVIEWER, rationale: RATIONALE_TEXT)
          end

          authorized = referral_in_priority_assignment_automatic_urgent
          review_priority!(authorized, priority: 2)
          authorized.update!(flagged_for_review: false, estimated_cost: 5_000)
          authorized.complete_priority_assignment!
          assert_equal "authorized", authorized.status

          vault_calls_before = @recording_vault.calls.size
          assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(authorized, priority: 2, reviewer: REVIEWER, rationale: RATIONALE_TEXT)
          end
          assert_equal vault_calls_before, @recording_vault.calls.size
        end
      end
    end

    test "review refused from another tenant context" do
      with_vault(@recording_vault) do
        referral = nil
        with_tenant(TENANT) { referral = referral_in_priority_assignment_automatic_urgent }

        with_tenant(OTHER_TENANT) do
          assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(referral, priority: 2, reviewer: REVIEWER, rationale: RATIONALE_TEXT)
          end
        end
        referral.reload
        refute priority_review_current?(referral)
        assert_empty @recording_vault.calls
      end
    end

    test "review refused with no tenant context" do
      with_vault(@recording_vault) do
        referral = nil
        with_tenant(TENANT) { referral = referral_in_priority_assignment_automatic_urgent }

        assert_raises(MedicalPriorityService::ReviewRefused) do
          MedicalPriorityService.review(referral, priority: 2, reviewer: REVIEWER, rationale: RATIONALE_TEXT)
        end
        referral.reload
        refute priority_review_current?(referral)
        assert_empty @recording_vault.calls
      end
    end

    # -- vault store failure ---------------------------------------------------

    test "vault StoreError leaves review columns unset" do
      failing = RecordingVaultTextGateway.new(
        raise_on_store: VaultTextGateway::StoreError.new("store failed")
      )
      with_vault(failing) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          snapshot = review_snapshot(referral)

          assert_raises(VaultTextGateway::StoreError) do
            MedicalPriorityService.review(
              referral,
              priority: 2,
              reviewer: REVIEWER,
              rationale: RATIONALE_TEXT
            )
          end
          referral.reload
          assert_equal snapshot, review_snapshot(referral)
        end
      end
    end

    # -- review does not survive eligibility loop-back ---------------------------

    test "review invalidated after return_to_eligibility_review loop when assign matches again" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          travel_to(REVIEW_TIME) do
            referral = referral_in_priority_assignment_automatic_urgent
            assert review_priority!(referral, priority: 2)
            referral.reload
            assert priority_review_current?(referral)

            assert referral.return_to_eligibility_review!
            assert_equal "eligibility_review", referral.status

            advance_from_eligibility_review_to_priority_assignment!(referral)
            assert_equal 2, referral.medical_priority
            assert_equal 2, referral.automatic_medical_priority
            assert_priority_review_invalidated_with_history!(referral)

            refute priority_review_current?(referral)
            assert_includes referral.authorization_blockers, BLOCKER
            referral.update!(flagged_for_review: false, estimated_cost: 5_000)
            exhaust_alternate_resources!(referral)
            refute referral.may_complete_priority_assignment?
            assert_raises(AASM::InvalidTransition) { referral.complete_priority_assignment! }

            assert review_priority!(referral, priority: 2)
            referral.reload
            assert priority_review_current?(referral)
            assert referral.may_complete_priority_assignment?
          end
        end
      end
    end

    test "review invalidated after return_to_eligibility_review from committee_review" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          travel_to(REVIEW_TIME) do
            referral = referral_in_priority_assignment_automatic_urgent
            review_priority!(referral, priority: 2)
            referral.update!(flagged_for_review: true, estimated_cost: 5_000)
            exhaust_alternate_resources!(referral)
            assert referral.complete_priority_assignment!
            assert_equal "committee_review", referral.status

            assert referral.return_to_eligibility_review!
            assert_equal "eligibility_review", referral.status

            advance_from_eligibility_review_to_priority_assignment!(referral)
            assert_priority_review_invalidated_with_history!(referral)
            refute priority_review_current?(referral)
            assert_includes referral.authorization_blockers, BLOCKER
            assert_raises(AASM::InvalidTransition) { referral.complete_priority_assignment! }
          end
        end
      end
    end

    # -- ReviewRefused messages ------------------------------------------------

    test "ReviewRefused message names the refusing rule exactly" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          referral.current_activity = "SYNTHETIC_UNSAVED_ACTIVITY"
          error = assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(
              referral,
              priority: 2,
              reviewer: LEAKY_REVIEWER,
              rationale: LEAKY_RATIONALE
            )
          end
          assert_equal REVIEW_REFUSED_MESSAGES.fetch(:unsaved_changes), error.message
          refute_includes error.message, LEAKY_REVIEWER
          refute_includes error.message, LEAKY_RATIONALE

          referral = referral_in_priority_assignment_automatic_urgent
          error = assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(
              referral,
              priority: 0,
              reviewer: LEAKY_REVIEWER,
              rationale: LEAKY_RATIONALE
            )
          end
          assert_equal REVIEW_REFUSED_MESSAGES.fetch(:invalid_priority), error.message
          refute_includes error.message, LEAKY_REVIEWER
          refute_includes error.message, LEAKY_RATIONALE

          error = assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(
              referral,
              priority: 2,
              reviewer: nil,
              rationale: LEAKY_RATIONALE
            )
          end
          assert_equal REVIEW_REFUSED_MESSAGES.fetch(:missing_reviewer), error.message
          refute_includes error.message, LEAKY_RATIONALE

          error = assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(
              referral,
              priority: 2,
              reviewer: LEAKY_REVIEWER,
              rationale: nil
            )
          end
          assert_equal REVIEW_REFUSED_MESSAGES.fetch(:missing_rationale), error.message
          refute_includes error.message, LEAKY_REVIEWER

          draft = create_referral_record
          error = assert_raises(MedicalPriorityService::ReviewRefused) do
            MedicalPriorityService.review(
              draft,
              priority: 2,
              reviewer: LEAKY_REVIEWER,
              rationale: LEAKY_RATIONALE
            )
          end
          assert_equal REVIEW_REFUSED_MESSAGES.fetch(:status_not_reviewable), error.message
          refute_includes error.message, LEAKY_REVIEWER
          refute_includes error.message, LEAKY_RATIONALE
        end
      end

      referral = nil
      with_tenant(TENANT) { referral = referral_in_priority_assignment_automatic_urgent }

      with_tenant(OTHER_TENANT) do
        error = assert_raises(MedicalPriorityService::ReviewRefused) do
          MedicalPriorityService.review(
            referral,
            priority: 2,
            reviewer: LEAKY_REVIEWER,
            rationale: LEAKY_RATIONALE
          )
        end
        assert_equal REVIEW_REFUSED_MESSAGES.fetch(:tenant_mismatch), error.message
        refute_includes error.message, LEAKY_REVIEWER
        refute_includes error.message, LEAKY_RATIONALE
      end

      denied_referral = nil
      with_tenant(TENANT) do
        denied_referral = referral_in_priority_assignment_automatic_urgent
        assert denied_referral.mark_denied!
      end

      with_tenant(OTHER_TENANT) do
        error = assert_raises(MedicalPriorityService::ReviewRefused) do
          MedicalPriorityService.review(
            denied_referral,
            priority: 2,
            reviewer: LEAKY_REVIEWER,
            rationale: LEAKY_RATIONALE
          )
        end
        assert_equal REVIEW_REFUSED_MESSAGES.fetch(:tenant_mismatch), error.message
        refute_equal REVIEW_REFUSED_MESSAGES.fetch(:status_not_reviewable), error.message
        refute_includes error.message, LEAKY_REVIEWER
        refute_includes error.message, LEAKY_RATIONALE
      end

      with_vault(@recording_vault) do
        referral = nil
        with_tenant(TENANT) { referral = referral_in_priority_assignment_automatic_urgent }

        error = assert_raises(MedicalPriorityService::ReviewRefused) do
          MedicalPriorityService.review(
            referral,
            priority: 2,
            reviewer: LEAKY_REVIEWER,
            rationale: LEAKY_RATIONALE
          )
        end
        assert_equal REVIEW_REFUSED_MESSAGES.fetch(:tenant_mismatch), error.message
        refute_includes error.message, LEAKY_REVIEWER
        refute_includes error.message, LEAKY_RATIONALE
      end
    end

    # -- PriorAuthorizationService.auto_authorizable? ----------------------------

    test "auto_authorizable false in priority_assignment without current review true once reviewed" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_automatic_urgent
        exhaust_alternate_resources!(referral)
        refute referral.requires_committee?
        refute priority_review_current?(referral)

        refute PriorAuthorizationService.auto_authorizable?(referral)

        with_vault(@recording_vault) do
          assert review_priority!(referral, priority: 2)
        end
        referral.reload
        assert priority_review_current?(referral)
        assert PriorAuthorizationService.auto_authorizable?(referral)
      end
    end

    # -- re-review retains original automatic priority ---------------------------

    test "re-review never copies reviewer priority into automatic_medical_priority" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          assert_equal 2, referral.automatic_medical_priority

          review_priority!(referral, priority: 3)
          referral.reload
          assert_equal 2, referral.automatic_medical_priority
          assert_equal 3, referral.reviewed_medical_priority
        end
      end
    end

    # -- dup and deny/defer paths ------------------------------------------------

    test "dup of a reviewed referral is not reviewed" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          assert priority_review_current?(referral)

          copy = referral.dup
          copy.referral_identifier = "rf_dup_#{SecureRandom.hex(4)}"
          copy.save!
          REVIEW_COLUMNS.each do |column|
            assert_nil copy.public_send(column), "expected #{column} unset on dup"
          end
          refute priority_review_current?(copy)
        end
      end
    end

    test "mark_denied from priority_assignment without review succeeds" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_automatic_urgent
        assert referral.mark_denied!
        assert_equal "denied", referral.status
      end
    end

    test "mark_deferred from priority_assignment without review succeeds" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_automatic_urgent
        assert referral.mark_deferred!
        assert_equal "deferred", referral.status
      end
    end

    # -- spec: unsaved review invalidation blocks authorization ---------------

    test "authorize refused when instance holds unsaved review invalidation after failed return_to_eligibility_review" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          original_identifier = referral.referral_identifier
          referral.update!(flagged_for_review: false, estimated_cost: 5_000)
          exhaust_alternate_resources!(referral)

          referral.referral_identifier = ""
          refute referral.return_to_eligibility_review!
          referral.referral_identifier = original_identifier

          assert_nil referral.reviewed_medical_priority
          assert_equal 2, PrcReferral.unscoped.find(referral.id).reviewed_medical_priority

          assert_raises(AASM::InvalidTransition) { referral.authorize! }

          row = PrcReferral.unscoped.find(referral.id)
          refute_equal "authorized", row.status
          refute_nil row.reviewed_medical_priority
        end
      end
    end

    # -- spec: non-bang transition save re-checks review against row ----------

    test "non-bang authorize save refused when row medical priority diverges from review" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          referral.update!(flagged_for_review: false, estimated_cost: 5_000)
          exhaust_alternate_resources!(referral)

          assert referral.authorize
          PrcReferral.find(referral.id).update_columns(medical_priority: 1)

          refute referral.save
          assert_raises(ActiveRecord::RecordNotSaved) { referral.save! }

          row = PrcReferral.unscoped.find(referral.id)
          refute_equal "authorized", row.status
          assert_equal 1, row.medical_priority
          assert_equal 2, row.reviewed_medical_priority
        end
      end
    end

    test "non-bang complete_priority_assignment save refused when row medical priority diverges from review" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          referral.update!(flagged_for_review: true, estimated_cost: 75_000)
          exhaust_alternate_resources!(referral)

          assert referral.complete_priority_assignment
          PrcReferral.find(referral.id).update_columns(medical_priority: 1)

          refute referral.save
          assert_raises(ActiveRecord::RecordNotSaved) { referral.save! }

          row = PrcReferral.unscoped.find(referral.id)
          refute_equal "committee_review", row.status
          assert_equal "priority_assignment", row.status
          assert_equal 1, row.medical_priority
          assert_equal 2, row.reviewed_medical_priority
        end
      end
    end

    test "save refused after rolled-back authorize when row medical priority diverges from review" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          referral.update!(flagged_for_review: false, estimated_cost: 5_000)
          exhaust_alternate_resources!(referral)

          PrcReferral.transaction(requires_new: true) do
            referral.authorize!
            raise ActiveRecord::Rollback
          end

          PrcReferral.find(referral.id).update_columns(medical_priority: 1)

          refute referral.save

          row = PrcReferral.unscoped.find(referral.id)
          assert_equal "priority_assignment", row.status
          assert_equal 1, row.medical_priority
          assert_equal 2, row.reviewed_medical_priority
        end
      end
    end

    test "save refused when committee_review mark rewritten to authorized after row medical priority diverges" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          referral.update!(flagged_for_review: true, estimated_cost: 75_000)
          exhaust_alternate_resources!(referral)

          assert referral.complete_priority_assignment
          PrcReferral.find(referral.id).update_columns(medical_priority: 1)

          referral.status = "authorized"
          assert_raises(ActiveRecord::RecordNotSaved) { referral.save! }

          row = PrcReferral.unscoped.find(referral.id)
          refute_equal "authorized", row.status
          assert_equal 1, row.medical_priority
          assert_equal 2, row.reviewed_medical_priority
        end
      end
    end

    test "authorization_blockers still names priority review after refused authorize save when row diverges" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          referral.update!(flagged_for_review: false, estimated_cost: 5_000)
          exhaust_alternate_resources!(referral)

          assert referral.authorize
          PrcReferral.find(referral.id).update_columns(medical_priority: 1)

          refute referral.save
          assert_includes referral.authorization_blockers, BLOCKER

          row = PrcReferral.unscoped.find(referral.id)
          refute_equal "authorized", row.status
        end
      end
    end

    test "stale instance refuses authorize after another instance marks denied" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          stale = PrcReferral.find(referral.id)
          stale.update!(flagged_for_review: false, estimated_cost: 5_000)
          exhaust_alternate_resources!(stale)
          assert priority_review_current?(stale)

          fresh = PrcReferral.find(referral.id)
          assert fresh.mark_denied!
          assert_equal "denied", PrcReferral.find(referral.id).status
          assert_equal "priority_assignment", stale.status

          assert_raises(AASM::InvalidTransition) { stale.authorize! }

          assert_equal "denied", PrcReferral.unscoped.find(referral.id).status
        end
      end
    end

    test "non-bang authorize save succeeds when review still matches row" do
      with_vault(@recording_vault) do
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
          referral.update!(flagged_for_review: false, estimated_cost: 5_000)
          exhaust_alternate_resources!(referral)

          assert referral.authorize
          assert referral.save

          assert_equal "authorized", PrcReferral.unscoped.find(referral.id).status
        end
      end
    end

    # -- spec: priority_review_current? tenant scope ----------------------------

    test "priority_review_current? without tenant uses instance tenant false under other tenant context" do
      with_vault(@recording_vault) do
        referral = nil
        with_tenant(TENANT) do
          referral = referral_in_priority_assignment_automatic_urgent
          review_priority!(referral, priority: 2)
          referral.reload
        end

        with_tenant(OTHER_TENANT) { refute referral.priority_review_current? }

        assert referral.priority_review_current?

        referral.tenant_identifier = OTHER_TENANT
        refute referral.priority_review_current?

        referral.reload
        assert referral.priority_review_current?
        with_tenant(TENANT) { assert referral.priority_review_current? }
      end
    end

    private

    def with_vault(gateway)
      previous = Corvid.configuration.vault_text_gateway
      Corvid.configure { |c| c.vault_text_gateway = gateway }
      yield
    ensure
      Corvid.configure { |c| c.vault_text_gateway = previous }
    end

    def review_priority!(referral, priority:)
      MedicalPriorityService.review(
        referral,
        priority: priority,
        reviewer: REVIEWER,
        rationale: RATIONALE_TEXT
      )
    end

    def review_snapshot(referral)
      REVIEW_COLUMNS.index_with { |column| referral.public_send(column) }
        .merge(
          medical_priority: referral.medical_priority,
          automatic_medical_priority: referral.automatic_medical_priority
        )
    end

    def priority_review_current?(referral)
      referral.priority_reviewed_by_identifier.present? &&
        referral.priority_reviewed_at.present? &&
        referral.reviewed_medical_priority.present? &&
        referral.priority_review_rationale_token.present? &&
        referral.medical_priority == referral.reviewed_medical_priority
    end

    def create_referral_record
      kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        estimated_cost: 5_000
      )
    end

    def seed_adapter(referral, urgent: true, medical_priority_level: nil)
      Corvid.adapter.add_referral(
        referral.referral_identifier,
        patient_identifier: PATIENT,
        status: "pending",
        estimated_cost: referral.estimated_cost || 5_000,
        emergent: false,
        urgent: urgent,
        medical_priority_level: medical_priority_level,
        chs_approval_status: "P",
        service_requested: "TEST"
      )
    end

    def seed_urgent_service_request(referral)
      seed_adapter(referral, urgent: true)
      referral.instance_variable_set(:@service_request, nil)
    end

    def stub_routine_service_request(referral)
      sr = OpenStruct.new(emergent?: false, urgent?: false, medical_priority_level: nil)
      referral.define_singleton_method(:service_request) { sr }
    end

    def complete_non_approval_checklist!(referral)
      checklist = referral.eligibility_checklist || referral.create_eligibility_checklist!(
        tenant_identifier: referral.tenant_identifier,
        facility_identifier: referral.facility_identifier
      )

      checklist.verify_item!(:application_complete, by: "clerk_1")
      checklist.verify_item!(:identity_verified, source: "manual")
      checklist.verify_item!(:insurance_verified, source: "manual")
      checklist.verify_item!(:residency_verified, source: "manual")
      checklist.verify_item!(:enrollment_verified, source: "manual")
      checklist.verify_item!(:clinical_necessity_documented, source: "manual")
    end

    def referral_in_alternate_resource_review
      referral = create_referral_record
      seed_adapter(referral)
      referral.submit!
      referral.begin_eligibility_review!
      complete_non_approval_checklist!(referral)
      referral.request_management_approval!
      referral.pending_approval_by = "pr_mgr"
      referral.approve_management!
      assert_equal "alternate_resource_review", referral.status
      referral
    end

    def referral_in_priority_assignment_without_assign
      referral = referral_in_alternate_resource_review
      create_all_determined_checks(referral)
      assert referral.verify_alternate_resources!
      assert_equal "priority_assignment", referral.status
      referral
    end

    def referral_in_priority_assignment_automatic_urgent
      referral = referral_in_priority_assignment_without_assign
      seed_urgent_service_request(referral)
      assert_equal 2, MedicalPriorityService.assign(referral)
      referral.reload
      referral
    end

    def advance_from_eligibility_review_to_priority_assignment!(referral)
      complete_non_approval_checklist!(referral)
      referral.request_management_approval!
      referral.pending_approval_by = "pr_mgr"
      referral.approve_management!
      create_all_determined_checks(referral)
      assert referral.verify_alternate_resources!
      assert_equal "priority_assignment", referral.status
      seed_urgent_service_request(referral)
      assert_equal 2, MedicalPriorityService.assign(referral)
      referral.reload
    end

    def assert_priority_review_invalidated_with_history!(referral)
      assert_nil referral.reviewed_medical_priority
      assert_equal REVIEWER, referral.priority_reviewed_by_identifier
      assert_equal REVIEW_TIME, referral.priority_reviewed_at
      assert_equal VAULT_TOKEN, referral.priority_review_rationale_token
    end
  end
end
