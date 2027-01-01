# frozen_string_literal: true

require "test_helper"

class Corvid::GovernedMigrationTest < ActiveSupport::TestCase
  TENANT = "tnt_gov_mig_spec"
  FACILITY = "fac_example"
  PATIENT = "pt_gov_mig_example"
  REASON_CONSENT_NOT_GRANTED = "Data Governance Board consent not granted"
  REASON_NO_RESOURCE_TYPES = "No resource types consented for release"
  NAMED_ACTOR = "pr_example_1"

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
      token = "nt_gov_mig_spec_#{@seq}"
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

  class RecordingTarget
    attr_reader :calls

    def initialize
      @calls = []
    end

    def reconcile!(patient_ref:, bundle:)
      @calls << { patient_ref: patient_ref, bundle: bundle }
      { success: true, posted: bundle.entries.size }
    end
  end

  setup do
    @original_vault_gateway = Corvid.configuration.vault_text_gateway
    @recording_gateway = RecordingVaultTextGateway.new
    Corvid.configure do |c|
      c.adapter = Corvid::Adapters::MockAdapter.new
      c.vault_text_gateway = @recording_gateway
    end
  end

  teardown do
    Corvid.configure { |c| c.vault_text_gateway = @original_vault_gateway }
  end

  # NEL, no-break space, ogham mark, em space, line separator, narrow no-break
  # space, ideographic space: all blank to Rails, none removed by String#strip.
  UNICODE_BLANKS = [ 0x0085, 0x00A0, 0x1680, 0x2003, 0x2028, 0x202F, 0x3000 ].freeze

  UNICODE_BLANKS.each do |codepoint|
    label = format("U+%04X", codepoint)

    test "refused consent with a #{label} only actor records pending_review not denied" do
      target = RecordingTarget.new
      with_tenant(TENANT) do
        kase = Corvid::Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
        consent = Corvid::Migration::BoardConsent.new(
          granted: false, consented_resource_types: [], actor_identifier: codepoint.chr(Encoding::UTF_8) * 2
        )
        bundle = Corvid::MigrationBundle.new(
          patient_ref: PATIENT,
          entries: [ { resource_type: "Condition", data: { "resourceType" => "Condition" } } ]
        )

        result = Corvid::GovernedMigration.new(target: target).run(
          case_record: kase, consent: consent, bundle: bundle
        )

        assert result.halted?
        assert_empty target.calls
        det = kase.reload.latest_determination
        assert_equal "pending_review", det.outcome
        assert_equal "automated", det.decision_method
        assert_nil det.determined_by_identifier
        assert_refusal_reason_preserved!(det, REASON_CONSENT_NOT_GRANTED)
      end
    end
  end

  # String#strip removes NUL but Rails does not treat it as blank.
  [ "\0", " \0", "\0\u00A0" ].each do |actor|
    test "refused consent with a #{actor.inspect} actor records pending_review without raising" do
      target = RecordingTarget.new
      with_tenant(TENANT) do
        kase = Corvid::Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
        consent = Corvid::Migration::BoardConsent.new(
          granted: false, consented_resource_types: [], actor_identifier: actor
        )
        bundle = Corvid::MigrationBundle.new(
          patient_ref: PATIENT,
          entries: [ { resource_type: "Condition", data: { "resourceType" => "Condition" } } ]
        )

        result = Corvid::GovernedMigration.new(target: target).run(
          case_record: kase, consent: consent, bundle: bundle
        )

        assert result.halted?
        assert_empty target.calls
        det = kase.reload.latest_determination
        assert_equal "pending_review", det.outcome
        assert_equal "automated", det.decision_method
        assert_nil det.determined_by_identifier
        assert_refusal_reason_preserved!(det, REASON_CONSENT_NOT_GRANTED)
      end
    end
  end

  UNICODE_BLANKS.each do |codepoint|
    test "granted consent with a #{format("U+%04X", codepoint)} only actor sends nothing" do
      target = RecordingTarget.new
      with_tenant(TENANT) do
        kase = Corvid::Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
        consent = Corvid::Migration::BoardConsent.new(
          granted: true, consented_resource_types: [ "Condition" ], actor_identifier: codepoint.chr(Encoding::UTF_8)
        )
        bundle = Corvid::MigrationBundle.new(
          patient_ref: PATIENT,
          entries: [ { resource_type: "Condition", data: { "resourceType" => "Condition" } } ]
        )

        assert_raises(ActiveRecord::RecordInvalid) do
          Corvid::GovernedMigration.new(target: target).run(case_record: kase, consent: consent, bundle: bundle)
        end
        assert_empty target.calls
      end
    end
  end

  test "missing consent with no actor records pending_review automated and does not deny" do
    target = RecordingTarget.new
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(
        patient_identifier: PATIENT,
        facility_identifier: FACILITY
      )
      bundle = Corvid::MigrationBundle.new(
        patient_ref: PATIENT,
        entries: [ { resource_type: "Condition", data: { "resourceType" => "Condition" } } ]
      )

      result = Corvid::GovernedMigration.new(target: target).run(
        case_record: kase, consent: nil, bundle: bundle
      )

      assert result.halted?
      assert_empty target.calls

      det = kase.reload.latest_determination
      assert_equal "pending_review", det.outcome
      assert_equal "automated", det.decision_method
      assert_nil det.determined_by_identifier
      assert_refusal_reason_preserved!(det, REASON_CONSENT_NOT_GRANTED)
    end
  end

  test "granted true with empty consented types and named actor halts as pending_review not denial" do
    target = RecordingTarget.new
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(
        patient_identifier: "pt_gov_mig_empty_types",
        facility_identifier: FACILITY
      )
      consent = Corvid::Migration::BoardConsent.new(
        granted: true,
        consented_resource_types: [],
        actor_identifier: NAMED_ACTOR
      )
      bundle = Corvid::MigrationBundle.new(
        patient_ref: "pt_gov_mig_empty_types",
        entries: [ { resource_type: "Condition", data: { "resourceType" => "Condition" } } ]
      )

      result = Corvid::GovernedMigration.new(target: target).run(
        case_record: kase, consent: consent, bundle: bundle
      )

      assert result.halted?
      assert_empty target.calls

      det = kase.reload.latest_determination
      assert_equal "pending_review", det.outcome
      assert_equal "automated", det.decision_method
      assert_nil det.determined_by_identifier
      assert_refusal_reason_preserved!(det, REASON_NO_RESOURCE_TYPES)
    end
  end

  test "unset granted with consented types and named actor halts as pending_review not denial" do
    target = RecordingTarget.new
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(
        patient_identifier: "pt_gov_mig_unset_granted",
        facility_identifier: FACILITY
      )
      consent = Corvid::Migration::BoardConsent.new(
        granted: nil,
        consented_resource_types: [ "Condition" ],
        actor_identifier: NAMED_ACTOR
      )
      bundle = Corvid::MigrationBundle.new(
        patient_ref: "pt_gov_mig_unset_granted",
        entries: [ { resource_type: "Condition", data: { "resourceType" => "Condition" } } ]
      )

      result = Corvid::GovernedMigration.new(target: target).run(
        case_record: kase, consent: consent, bundle: bundle
      )

      assert result.halted?
      assert_empty target.calls

      det = kase.reload.latest_determination
      assert_equal "pending_review", det.outcome
      assert_equal "automated", det.decision_method
      assert_nil det.determined_by_identifier
      assert_refusal_reason_preserved!(det, REASON_CONSENT_NOT_GRANTED)
    end
  end

  test "refused consent with named actor records denied staff_review" do
    target = RecordingTarget.new
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(
        patient_identifier: "pt_gov_mig_named",
        facility_identifier: FACILITY
      )
      consent = Corvid::Migration::BoardConsent.new(
        granted: false,
        consented_resource_types: [],
        actor_identifier: "pr_example_1"
      )
      bundle = Corvid::MigrationBundle.new(
        patient_ref: "pt_gov_mig_named",
        entries: [ { resource_type: "Condition", data: { "resourceType" => "Condition" } } ]
      )

      result = Corvid::GovernedMigration.new(target: target).run(
        case_record: kase, consent: consent, bundle: bundle
      )

      assert result.halted?
      assert_empty target.calls

      det = kase.reload.latest_determination
      assert_equal "denied", det.outcome
      assert_equal "staff_review", det.decision_method
      assert_equal NAMED_ACTOR, det.determined_by_identifier
      assert_refusal_reason_preserved!(det, REASON_CONSENT_NOT_GRANTED)
    end
  end

  test "refused consent with blank actor records pending_review not denied" do
    target = RecordingTarget.new
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(
        patient_identifier: "pt_gov_mig_blank_actor",
        facility_identifier: FACILITY
      )
      consent = Corvid::Migration::BoardConsent.new(
        granted: false,
        consented_resource_types: [],
        actor_identifier: "   "
      )
      bundle = Corvid::MigrationBundle.new(
        patient_ref: "pt_gov_mig_blank_actor",
        entries: [ { resource_type: "Condition", data: { "resourceType" => "Condition" } } ]
      )

      assert_nothing_raised do
        Corvid::GovernedMigration.new(target: target).run(
          case_record: kase, consent: consent, bundle: bundle
        )
      end

      det = kase.reload.latest_determination
      assert_equal "pending_review", det.outcome
      assert_equal "automated", det.decision_method
      assert_nil det.determined_by_identifier
      assert_empty target.calls
      assert_refusal_reason_preserved!(det, REASON_CONSENT_NOT_GRANTED)
    end
  end

  private

  def assert_refusal_reason_preserved!(determination, expected_reason)
    assert determination.reasons_token.present?,
           "refusal audit must persist the gate reason token"

    resolved = @recording_gateway.fetch(determination.reasons_token)
    resolved ||= Corvid.adapter.fetch_text(determination.reasons_token)
    resolved ||= Corvid.vault_text_gateway.fetch(determination.reasons_token)

    assert_equal expected_reason, resolved,
                 "gate reason must round-trip through the configured text gateway"
  end
end
