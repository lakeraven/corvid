# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

class Corvid::DeterminationTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT = "tnt_det_test"
  REVIEWER = "pr_example_1"
  DENIAL_REASON = "Service available at an alternate resource"

  class RecordingVaultTextGateway
    attr_reader :calls, :tokens

    def initialize
      @calls = []
      @tokens = {}
      @seq = 0
    end

    def store(case_token:, kind:, text:)
      @calls << { case_token: case_token, kind: kind, text: text }
      @seq += 1
      token = "nt_det_spec_#{@seq}"
      @tokens[token] = text
      token
    end

    def fetch(token)
      @tokens[token]
    end

    def dereference(token)
      fetch(token)
    end
  end

  setup do
    @original_vault_gateway = Corvid.configuration.vault_text_gateway
    @recording_gateway = RecordingVaultTextGateway.new
    Corvid.configure { |c| c.vault_text_gateway = @recording_gateway }
  end

  teardown do
    Corvid.configure { |c| c.vault_text_gateway = @original_vault_gateway }
  end

  test "creates with polymorphic determinable" do
    with_tenant(TENANT) do
      referral = create_referral
      det = Corvid::Determination.create!(
        determinable: referral,
        decision_method: "staff_review",
        outcome: "approved",
        determined_by_identifier: "pr_001",
        reasons_token: "tok_test"
      )
      assert det.persisted?
      assert det.approved?
    end
  end

  test "automated determination does not require determined_by" do
    with_tenant(TENANT) do
      det = Corvid::Determination.new(
        determinable: create_referral,
        decision_method: "automated",
        outcome: "approved"
      )
      assert det.valid?
    end
  end

  test "manual determination requires determined_by" do
    with_tenant(TENANT) do
      det = Corvid::Determination.new(
        determinable: create_referral,
        decision_method: "staff_review",
        outcome: "approved",
        determined_by_identifier: nil
      )
      refute det.valid?
    end
  end

  test "outcome enum values" do
    with_tenant(TENANT) do
      referral = create_referral
      %w[approved deferred].each do |outcome|
        det = Corvid::Determination.create!(
          determinable: referral, decision_method: "automated", outcome: outcome
        )
        assert det.send("#{outcome}?")
      end
      denied = Corvid::Determination.create!(
        determinable: referral,
        decision_method: "staff_review",
        outcome: "denied",
        determined_by_identifier: REVIEWER,
        reasons_token: "tok_denied_enum"
      )
      assert denied.denied?
    end
  end

  # -- Defaults ---------------------------------------------------------------

  test "outcome can be set to pending_review" do
    with_tenant(TENANT) do
      det = Corvid::Determination.new(
        determinable: create_referral,
        decision_method: :automated,
        outcome: :pending_review
      )
      assert det.pending_review?
    end
  end

  # -- Validations: denials require a named reviewer and a specific reason ---

  test "denial with automated decision_method is refused" do
    with_tenant(TENANT) do
      det = Corvid::Determination.new(
        determinable: create_referral,
        decision_method: "automated",
        outcome: :denied,
        reasons_token: "tok_automated_denied"
      )
      refute det.valid?
      assert det.errors[:decision_method].any? { |m| m.match?(/human reviewer/i) },
             "expected message that a denial requires a human reviewer"
    end
  end

  test "denial with automated method is refused even when determined_by_identifier is set" do
    with_tenant(TENANT) do
      det = Corvid::Determination.new(
        determinable: create_referral,
        decision_method: "automated",
        outcome: :denied,
        determined_by_identifier: REVIEWER,
        reasons_token: "tok_automated_with_reviewer"
      )
      refute det.valid?
      assert det.errors[:decision_method].any? { |m| m.match?(/human reviewer/i) }
    end
  end

  test "denial with staff_review refuses blank determined_by_identifier" do
    with_tenant(TENANT) do
      det = Corvid::Determination.new(
        determinable: create_referral,
        decision_method: "staff_review",
        outcome: :denied,
        determined_by_identifier: nil,
        reasons_token: "tok_no_reviewer"
      )
      refute det.valid?
      assert det.errors[:determined_by_identifier].any?
    end
  end

  test "denial with committee_review refuses blank determined_by_identifier" do
    with_tenant(TENANT) do
      det = Corvid::Determination.new(
        determinable: create_referral,
        decision_method: "committee_review",
        outcome: :denied,
        determined_by_identifier: "  ",
        reasons_token: "tok_committee_blank_reviewer"
      )
      refute det.valid?
      assert det.errors[:determined_by_identifier].any?
    end
  end

  test "requires reasons_token when denied" do
    with_tenant(TENANT) do
      base = {
        determinable: create_referral,
        decision_method: "staff_review",
        outcome: :denied,
        determined_by_identifier: REVIEWER
      }
      [ nil, "   " ].each do |token|
        det = Corvid::Determination.new(**base, reasons_token: token)
        refute det.valid?, "expected invalid when reasons_token is #{token.inspect}"
        assert det.errors[:reasons_token].any?
      end
    end
  end

  test "record_determination! refuses denial without reasons and without reasons_token" do
    with_tenant(TENANT) do
      kase = create_case_row(patient_identifier: "pt_det_no_reason", facility_identifier: "fac_example")
      assert_no_difference -> { Corvid::Determination.count } do
        assert_raises(ActiveRecord::RecordInvalid) do
          kase.record_determination!(
            outcome: "denied",
            decision_method: "staff_review",
            determined_by_identifier: REVIEWER,
            reasons: []
          )
        end
      end
      assert_empty @recording_gateway.calls,
                   "blank denial must not write to the vault text gateway"
    end
  end

  test "record_determination! refuses denial with only blank reason strings" do
    with_tenant(TENANT) do
      kase = create_case_row(patient_identifier: "pt_det_blank_reasons", facility_identifier: "fac_example")
      assert_no_difference -> { Corvid::Determination.count } do
        assert_raises(ActiveRecord::RecordInvalid) do
          kase.record_determination!(
            outcome: "denied",
            decision_method: "staff_review",
            determined_by_identifier: REVIEWER,
            reasons: [ "  ", nil, "" ]
          )
        end
      end
      assert_empty @recording_gateway.calls
    end
  end

  test "record_determination! stores only non-blank reasons for a denial" do
    with_tenant(TENANT) do
      kase = create_case_row(patient_identifier: "pt_det_mixed_reasons", facility_identifier: "fac_example")
      kase.record_determination!(
        outcome: "denied",
        decision_method: "staff_review",
        determined_by_identifier: REVIEWER,
        reasons: [ "  ", "Keep me", nil ]
      )

      store = @recording_gateway.calls.find { |c| c[:kind] == :reason }
      assert_equal "Keep me", store[:text]

      det = kase.determinations.last
      assert_equal REVIEWER, det.determined_by_identifier
      assert_equal "staff_review", det.decision_method
      assert_equal @recording_gateway.fetch(det.reasons_token), "Keep me"
    end
  end

  test "complete denial persists staff_review reviewer reason and resolvable token" do
    with_tenant(TENANT) do
      kase = create_case_row(patient_identifier: "pt_det_complete", facility_identifier: "fac_example")
      kase.record_determination!(
        outcome: "denied",
        decision_method: "staff_review",
        determined_by_identifier: REVIEWER,
        reasons: [ DENIAL_REASON ]
      )

      det = kase.determinations.last
      assert det.denied?
      assert_equal "staff_review", det.decision_method
      assert_equal REVIEWER, det.determined_by_identifier
      assert_equal DENIAL_REASON, @recording_gateway.fetch(det.reasons_token)
    end
  end

  test "automated approval and deferral do not require a reviewer" do
    with_tenant(TENANT) do
      referral = create_referral
      approval = Corvid::Determination.create!(
        determinable: referral, decision_method: "automated", outcome: "approved"
      )
      deferral = Corvid::Determination.create!(
        determinable: referral, decision_method: "automated", outcome: "deferred"
      )
      assert approval.persisted?
      assert deferral.persisted?
      assert_nil approval.determined_by_identifier
      assert_nil deferral.determined_by_identifier
    end
  end

  test "updating an automated approval to denied is refused" do
    with_tenant(TENANT) do
      det = Corvid::Determination.create!(
        determinable: create_referral,
        decision_method: "automated",
        outcome: "approved"
      )
      assert_raises(ActiveRecord::RecordInvalid) do
        det.update!(outcome: "denied", reasons_token: "tok_flip_to_denied")
      end
      assert det.reload.approved?
    end
  end

  test "legacy automated denied row inserted with validate false is not rewritten on benign update" do
    with_tenant(TENANT) do
      referral = create_referral
      legacy = Corvid::Determination.new(
        determinable: referral,
        tenant_identifier: TENANT,
        decision_method: "automated",
        outcome: "denied",
        reasons_token: "tok_legacy_denied",
        determined_at: Time.zone.parse("2001-03-17 12:00:00")
      )
      legacy.save!(validate: false)
      token_before = legacy.reasons_token

      legacy.update!(determined_at: Time.zone.parse("2001-03-17 13:00:00"))

      assert_equal token_before, legacy.reload.reasons_token
      assert legacy.decision_method_automated?
      assert legacy.denied?
    end
  end

  test "record_determination! refuses automated denial through Determinable" do
    with_tenant(TENANT) do
      kase = create_case_row(patient_identifier: "pt_det_rec_auto", facility_identifier: "fac_example")
      assert_no_difference -> { Corvid::Determination.count } do
        assert_raises(ActiveRecord::RecordInvalid) do
          kase.record_determination!(
            outcome: "denied",
            decision_method: "automated",
            reasons: [ DENIAL_REASON ]
          )
        end
      end
      assert_empty @recording_gateway.calls,
                   "refused denial must not write to the vault text gateway"
    end
  end

  test "record_determination! refuses staff_review denial with nil reviewer without vault writes" do
    with_tenant(TENANT) do
      kase = create_case_row(patient_identifier: "pt_det_rec_nil_reviewer", facility_identifier: "fac_example")
      assert_no_difference -> { Corvid::Determination.count } do
        assert_raises(ActiveRecord::RecordInvalid) do
          kase.record_determination!(
            outcome: "denied",
            decision_method: "staff_review",
            determined_by_identifier: nil,
            reasons: [ DENIAL_REASON ]
          )
        end
      end
      assert_empty @recording_gateway.calls
    end
  end

  test "record_determination! refuses staff_review denial with blank reviewer without vault writes" do
    with_tenant(TENANT) do
      kase = create_case_row(patient_identifier: "pt_det_rec_blank_reviewer", facility_identifier: "fac_example")
      assert_no_difference -> { Corvid::Determination.count } do
        assert_raises(ActiveRecord::RecordInvalid) do
          kase.record_determination!(
            outcome: "denied",
            decision_method: "staff_review",
            determined_by_identifier: "  ",
            reasons: [ DENIAL_REASON ]
          )
        end
      end
      assert_empty @recording_gateway.calls
    end
  end

  test "record_determination! refuses denied outcome with default automated decision_method" do
    with_tenant(TENANT) do
      kase = create_case_row(patient_identifier: "pt_det_rec_default_method", facility_identifier: "fac_example")
      assert_raises(ActiveRecord::RecordInvalid) do
        kase.record_determination!(outcome: "denied", reasons: [ DENIAL_REASON ])
      end
    end
  end

  test "deny! raises when determined_by_identifier is nil" do
    with_tenant(TENANT) do
      kase = create_case_row(patient_identifier: "pt_det_deny_no_reviewer", facility_identifier: "fac_example")
      assert_raises(ActiveRecord::RecordInvalid) do
        kase.deny!(reasons: [ "x reason" ], determined_by_identifier: nil)
      end
    end
  end

  # -- Timestamps -------------------------------------------------------------

  test "sets determined_at on create" do
    with_tenant(TENANT) do
      det = Corvid::Determination.create!(
        determinable: create_referral,
        decision_method: "automated",
        outcome: "approved"
      )
      assert_not_nil det.determined_at
    end
  end

  test "can override determined_at" do
    with_tenant(TENANT) do
      custom_time = 1.day.ago
      det = Corvid::Determination.create!(
        determinable: create_referral,
        decision_method: "automated",
        outcome: "approved",
        determined_at: custom_time
      )
      assert_in_delta custom_time.to_i, det.determined_at.to_i, 1
    end
  end

  # -- Scopes -----------------------------------------------------------------

  test "chronological scope orders by created_at asc" do
    with_tenant(TENANT) do
      referral = create_referral
      d1 = Corvid::Determination.create!(determinable: referral, decision_method: "automated", outcome: "pending_review", created_at: 2.days.ago)
      d2 = Corvid::Determination.create!(determinable: referral, decision_method: "automated", outcome: "approved", created_at: 1.day.ago)
      d3 = Corvid::Determination.create!(determinable: referral, decision_method: "automated", outcome: "approved", created_at: Time.current)

      ordered = Corvid::Determination.chronological
      assert_equal [ d1, d2, d3 ], ordered.to_a
    end
  end

  test "reverse_chronological scope orders by created_at desc" do
    with_tenant(TENANT) do
      referral = create_referral
      d1 = Corvid::Determination.create!(determinable: referral, decision_method: "automated", outcome: "pending_review", created_at: 2.days.ago)
      d2 = Corvid::Determination.create!(determinable: referral, decision_method: "automated", outcome: "approved", created_at: Time.current)

      ordered = Corvid::Determination.reverse_chronological
      assert_equal d2, ordered.first
    end
  end

  # -- Summary ----------------------------------------------------------------

  test "summary includes decision method and outcome" do
    with_tenant(TENANT) do
      det = Corvid::Determination.new(
        determinable: create_referral,
        decision_method: :automated,
        outcome: :approved,
        reasons_token: "tok_elig"
      )
      summary = det.summary
      assert_includes summary, "Automated"
      assert_includes summary, "Approved"
    end
  end

  # -- decision_method enum ---------------------------------------------------

  test "decision_method enum includes expected values" do
    expected_keys = %w[automated staff_review committee_review]
    assert_equal expected_keys.sort, Corvid::Determination.decision_methods.keys.sort
  end

  test "outcome enum includes expected values" do
    expected_keys = %w[approved denied deferred pending_review]
    assert_equal expected_keys.sort, Corvid::Determination.outcomes.keys.sort
  end

  # -- Determination data via adapter -----------------------------------------

  test "determination_data_token stores reference" do
    with_tenant(TENANT) do
      det = Corvid::Determination.create!(
        determinable: create_referral,
        decision_method: "automated",
        outcome: "approved",
        determination_data_token: "tok_data_123"
      )
      det.reload
      assert_equal "tok_data_123", det.determination_data_token
    end
  end

  test "reasons_token stores and reloads" do
    with_tenant(TENANT) do
      det = Corvid::Determination.create!(
        determinable: create_referral,
        decision_method: "staff_review",
        outcome: "denied",
        determined_by_identifier: REVIEWER,
        reasons_token: "tok_reasons_abc"
      )
      det.reload
      assert_equal "tok_reasons_abc", det.reasons_token
    end
  end

  # -- valid with all fields --------------------------------------------------

  test "valid with all required fields" do
    with_tenant(TENANT) do
      det = Corvid::Determination.new(
        determinable: create_referral,
        decision_method: :automated,
        outcome: :approved,
        reasons_token: "tok_reason"
      )
      assert det.valid?
    end
  end

  private

  def create_referral
    c = create_case_row(patient_identifier: "pt_det", lifecycle_status: "intake", facility_identifier: "fac_test")
    create_prc_referral_row(kase: c, referral_identifier: "ref_#{SecureRandom.hex(4)}")
  end
end
