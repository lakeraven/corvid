# frozen_string_literal: true

require "test_helper"
require_relative "../../support/opaque_token_samples"

module Corvid
  # Red-first spec for issue #705: database CHECKs on the three columns that
  # could hold arbitrary text at rest. Every write here bypasses the model
  # (update_columns / raw SQL), so the database alone must refuse it.
  class DbTokenConstraintsTest < ActiveSupport::TestCase
    S = OpaqueTokenSamples
    TENANT = "tnt_db_token_constraints"

    CHECKS = {
      "corvid_fmap_determinations" => %w[
        corvid_fmap_determinations_claim_identifier_check
        corvid_fmap_determinations_evidence_refs_check
      ],
      "corvid_prc_referrals" => %w[
        corvid_prc_referrals_current_activity_code_check
        corvid_prc_referrals_reviewer_identifier_check
        corvid_prc_referrals_reviewer_activity_pair_check
      ]
    }.freeze

    NOT_PRACTITIONER_TOKENS = S::NOT_VAULT_TOKENS.transform_values { |value|
      value.sub(/\Adc/, "pr").sub(/\ADC/, "PR").sub(/\ADc/, "Pr")
    }.merge(
      "patient token" => S::PATIENT_TOKEN,
      "tenant token" => S::TENANT_TOKEN,
      "three-letter pr-prefixed token" => "pra_#{S::BODY}",
      "engine claim identifier" => S::ENGINE_CLAIM_IDENTIFIER
    ).freeze

    CHECKS.each do |table, names|
      names.each do |name|
        test "#{table} carries the #{name} constraint" do
          assert check_constraint_exists?(table, name), "expected CHECK #{name} on #{table}"
        end
      end
    end

    # ---- corvid_fmap_determinations.claim_identifier ------------------------

    test "the database has claim_identifier and no claim_reference" do
      columns = connection.columns("corvid_fmap_determinations").map(&:name)
      assert_includes columns, "claim_identifier"
      refute_includes columns, "claim_reference"
    end

    test "claim_identifier accepts NULL, a vault token and the engine claim identifier" do
      with_tenant(TENANT) do
        determination = create_fmap_determination!
        assert_db_accepts(determination, claim_identifier: S::VAULT_CLAIM_TOKEN)
        assert_db_accepts(determination, claim_identifier: S::ENGINE_CLAIM_IDENTIFIER)
        assert_db_accepts(determination, claim_identifier: "CLM_#{ULID.generate}")
        assert_db_accepts(determination, claim_identifier: "tnt_#{ULID.generate}")
        assert_db_accepts(determination, claim_identifier: nil)
      end
    end

    S::NOT_CLAIM_IDENTIFIERS.each do |label, value|
      test "the database refuses a claim_identifier that is #{label}" do
        with_tenant(TENANT) do
          determination = create_fmap_determination!
          assert_db_rejects(determination, claim_identifier: value)
          assert_nil determination.reload.claim_identifier
        end
      end
    end

    # ---- corvid_fmap_determinations.evidence_refs ---------------------------

    test "evidence_refs accepts an empty array and typed vault-token entries" do
      with_tenant(TENANT) do
        determination = create_fmap_determination!
        assert_db_accepts(determination, evidence_refs: [ evidence(S::EVIDENCE_TOKEN) ])
        assert_db_accepts(determination, evidence_refs: [ evidence(S::EVIDENCE_TOKEN), evidence("pt_#{ULID.generate}"),
                                                          evidence("tnt_#{ULID.generate}") ])
        assert_db_accepts(determination, evidence_refs: [])
        assert_db_rejects(determination, evidence_refs: [ evidence("SYNTHETIC EVIDENCE 001") ])
      end
    end

    S::NOT_VAULT_TOKENS.each do |label, value|
      test "the database refuses an evidence ref that is #{label}" do
        with_tenant(TENANT) do
          determination = create_fmap_determination!
          assert_db_rejects(determination, evidence_refs: [ evidence(value) ])
          assert_db_rejects(determination, evidence_refs: [ evidence(S::EVIDENCE_TOKEN), evidence(value) ])
          assert_equal [], determination.reload.evidence_refs
        end
      end
    end

    test "the database refuses an engine claim identifier as an evidence ref" do
      with_tenant(TENANT) do
        assert_db_rejects(create_fmap_determination!, evidence_refs: [ evidence(S::ENGINE_CLAIM_IDENTIFIER) ])
      end
    end

    test "the database refuses evidence_refs that is not a JSON array" do
      with_tenant(TENANT) do
        determination = create_fmap_determination!
        assert_db_rejects(determination, evidence_refs: evidence(S::EVIDENCE_TOKEN))
        assert_db_rejects(determination, evidence_refs: S::EVIDENCE_TOKEN)
        assert_db_rejects(determination, evidence_refs: 456)
        assert_db_rejects(determination, evidence_refs: true)
        assert_db_rejects_sql(determination, "evidence_refs = 'null'::jsonb")
      end
    end

    test "the database refuses a non-object evidence element" do
      with_tenant(TENANT) do
        determination = create_fmap_determination!
        assert_db_rejects(determination, evidence_refs: [ S::EVIDENCE_TOKEN ])
        assert_db_rejects(determination, evidence_refs: [ [ "aian_status", S::EVIDENCE_TOKEN ] ])
        assert_db_rejects(determination, evidence_refs: [ 456 ])
        assert_db_rejects(determination, evidence_refs: [ nil ])
        assert_db_rejects(determination, evidence_refs: [ evidence(S::EVIDENCE_TOKEN), "SYNTHETIC EVIDENCE 001" ])
      end
    end

    test "the database refuses an evidence element with an extra key" do
      with_tenant(TENANT) do
        determination = create_fmap_determination!
        assert_db_rejects(determination,
                          evidence_refs: [ evidence(S::EVIDENCE_TOKEN).merge("note" => "SYNTHETIC NOTE 001") ])
      end
    end

    test "the database refuses an evidence element with a missing key" do
      with_tenant(TENANT) do
        determination = create_fmap_determination!
        assert_db_rejects(determination, evidence_refs: [ { "supports" => "aian_status" } ])
        assert_db_rejects(determination, evidence_refs: [ { "ref" => S::EVIDENCE_TOKEN } ])
        assert_db_rejects(determination, evidence_refs: [ {} ])
        # Two keys, but not the two: an "exactly two keys" count alone is not enough.
        assert_db_rejects(determination, evidence_refs: [ { "supports" => "aian_status", "note" => S::EVIDENCE_TOKEN } ])
        assert_db_rejects(determination, evidence_refs: [ { "ref" => S::EVIDENCE_TOKEN, "note" => "aian_status" } ])
      end
    end

    test "the database refuses an evidence ref that is not a JSON string" do
      with_tenant(TENANT) do
        determination = create_fmap_determination!
        assert_db_rejects(determination, evidence_refs: [ { "supports" => "aian_status", "ref" => 123_456 } ])
        assert_db_rejects(determination, evidence_refs: [ { "supports" => "aian_status", "ref" => nil } ])
        assert_db_rejects(determination, evidence_refs: [ { "supports" => "aian_status", "ref" => true } ])
        assert_db_rejects(determination, evidence_refs: [ { "supports" => "aian_status", "ref" => [ S::EVIDENCE_TOKEN ] } ])
        assert_db_rejects(determination,
                          evidence_refs: [ { "supports" => "aian_status", "ref" => { "token" => S::EVIDENCE_TOKEN } } ])
      end
    end

    test "the database refuses an unknown supports kind" do
      with_tenant(TENANT) do
        determination = create_fmap_determination!
        assert_db_rejects(determination, evidence_refs: [ { "supports" => "received_through", "ref" => S::EVIDENCE_TOKEN } ])
        assert_db_rejects(determination, evidence_refs: [ { "supports" => "AIAN_STATUS", "ref" => S::EVIDENCE_TOKEN } ])
        assert_db_rejects(determination, evidence_refs: [ { "supports" => "", "ref" => S::EVIDENCE_TOKEN } ])
        assert_db_rejects(determination, evidence_refs: [ { "supports" => nil, "ref" => S::EVIDENCE_TOKEN } ])
        assert_db_rejects(determination, evidence_refs: [ { "supports" => [ "aian_status" ], "ref" => S::EVIDENCE_TOKEN } ])
      end
    end

    test "the evidence CHECK covers every caller evidence kind the model accepts" do
      with_tenant(TENANT) do
        determination = create_fmap_determination!
        assert_equal %w[aian_status], FmapRule::CALLER_EVIDENCE_KINDS,
                     "a new caller evidence kind needs the evidence_refs CHECK and this spec extended"
        FmapRule::CALLER_EVIDENCE_KINDS.each do |kind|
          assert_db_accepts(determination, evidence_refs: [ { "supports" => kind, "ref" => S::EVIDENCE_TOKEN } ])
        end
        assert_db_rejects(determination, evidence_refs: [ { "supports" => "synthetic_kind", "ref" => S::EVIDENCE_TOKEN } ])
      end
    end

    # ---- corvid_prc_referrals ---------------------------------------------

    test "the database has the activity code and reviewer columns and no current_activity" do
      columns = connection.columns("corvid_prc_referrals").map(&:name)
      assert_includes columns, "current_activity_code"
      assert_includes columns, "reviewer_identifier"
      refute_includes columns, "current_activity"
    end

    test "current_activity_code accepts NULL and the code that needs no reviewer" do
      with_tenant(TENANT) do
        referral = create_prc_referral!
        assert_db_accepts(referral, current_activity_code: "submitted_via_fhir_pas")
        assert_db_accepts(referral, current_activity_code: nil)
      end
    end

    test "the database vocabulary is exactly PrcReferral::ACTIVITY_CODES" do
      with_tenant(TENANT) do
        PrcReferral::ACTIVITY_CODES.each do |code|
          referral = create_prc_referral!
          reviewer = code == "assigned_to_reviewer" ? S::PRACTITIONER_TOKEN : nil
          assert_db_accepts(referral, current_activity_code: code, reviewer_identifier: reviewer)
        end
      end
    end

    [
      "Assigned to reviewer 456", "Submitted via FHIR PAS", "ASSIGNED_TO_REVIEWER", "SUBMITTED_VIA_FHIR_PAS",
      "submitted_via_fhir_pas ", " submitted_via_fhir_pas", "submitted_via_fhir_pas\n", "synthetic_activity", ""
    ].each do |value|
      test "the database refuses the activity code #{value.inspect}" do
        with_tenant(TENANT) do
          referral = create_prc_referral!
          assert_db_rejects(referral, current_activity_code: value)
          assert_nil referral.reload.current_activity_code
        end
      end
    end

    test "the database accepts assigned_to_reviewer with a practitioner token" do
      with_tenant(TENANT) do
        referral = create_prc_referral!
        assert_db_accepts(referral, current_activity_code: "assigned_to_reviewer",
                                    reviewer_identifier: S::PRACTITIONER_TOKEN)
        assert_db_accepts(referral, current_activity_code: "assigned_to_reviewer",
                                    reviewer_identifier: "pr_#{ULID.generate}")
        assert_db_accepts(referral, current_activity_code: nil, reviewer_identifier: nil)
      end
    end

    NOT_PRACTITIONER_TOKENS.each do |label, value|
      test "the database refuses a reviewer_identifier that is #{label}" do
        with_tenant(TENANT) do
          referral = create_prc_referral!
          assert_db_rejects(referral, current_activity_code: "assigned_to_reviewer", reviewer_identifier: value)
          referral.reload
          assert_nil referral.reviewer_identifier
          assert_nil referral.current_activity_code
        end
      end
    end

    test "the database refuses assigned_to_reviewer without a reviewer" do
      with_tenant(TENANT) do
        referral = create_prc_referral!
        assert_db_rejects(referral, current_activity_code: "assigned_to_reviewer")
        assert_db_rejects(referral, current_activity_code: "assigned_to_reviewer", reviewer_identifier: nil)
      end
    end

    test "the database refuses a reviewer without the assigned_to_reviewer code" do
      with_tenant(TENANT) do
        referral = create_prc_referral!
        assert_db_rejects(referral, reviewer_identifier: S::PRACTITIONER_TOKEN)
        assert_db_rejects(referral, current_activity_code: nil, reviewer_identifier: S::PRACTITIONER_TOKEN)
        assert_db_rejects(referral, current_activity_code: "submitted_via_fhir_pas",
                                    reviewer_identifier: S::PRACTITIONER_TOKEN)
      end
    end

    test "the database refuses dropping the code while a reviewer is still stored" do
      with_tenant(TENANT) do
        referral = create_prc_referral!
        assert_db_accepts(referral, current_activity_code: "assigned_to_reviewer",
                                    reviewer_identifier: S::PRACTITIONER_TOKEN)
        assert_db_rejects(referral, current_activity_code: nil)
        assert_db_rejects(referral, current_activity_code: "submitted_via_fhir_pas")
        assert_db_rejects(referral, reviewer_identifier: nil)
      end
    end

    private

    def connection
      ActiveRecord::Base.connection
    end

    def check_constraint_exists?(table, name)
      sql = <<~SQL.squish
        SELECT 1
        FROM pg_constraint c
        INNER JOIN pg_class t ON c.conrelid = t.oid
        WHERE t.relname = #{connection.quote(table)}
          AND c.conname = #{connection.quote(name)}
          AND c.contype = 'c'
        LIMIT 1
      SQL
      connection.select_value(sql).present?
    end

    def evidence(ref)
      { "supports" => "aian_status", "ref" => ref }
    end

    def assert_db_rejects(record, attrs)
      error = assert_raises(ActiveRecord::StatementInvalid) do
        record.class.transaction(requires_new: true) do
          record.update_columns(attrs)
        end
      end
      assert_check_violation(error)
    end

    def assert_db_rejects_sql(record, assignment)
      error = assert_raises(ActiveRecord::StatementInvalid) do
        record.class.transaction(requires_new: true) do
          connection.execute("UPDATE #{record.class.quoted_table_name} SET #{assignment} WHERE id = #{record.id.to_i}")
        end
      end
      assert_check_violation(error)
    end

    def assert_check_violation(error)
      message = error.cause&.message || error.message
      assert message.match?(/check constraint/i), "expected a CHECK violation, got: #{error.class}"
    end

    def assert_db_accepts(record, attrs)
      record.class.transaction(requires_new: true) do
        record.update_columns(attrs)
      end
      record.reload
      attrs.each do |key, expected|
        actual = record.read_attribute(key)
        if expected.nil?
          assert_nil actual, "expected #{key} to accept NULL"
        else
          assert_equal expected, actual, "expected #{key} to accept the value"
        end
      end
    end

    def create_prc_referral!
      kase = Case.create!(patient_identifier: "pt_tok_#{SecureRandom.hex(3)}", facility_identifier: "fac_tok")
      PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_tok_#{SecureRandom.hex(4)}",
        facility_identifier: "fac_tok"
      )
    end

    def create_fmap_determination!
      FmapDetermination.create!(
        encounter_identifier: "enc_tok_#{SecureRandom.hex(4)}",
        date_of_service: Date.new(2022, 6, 1),
        jurisdiction: "XA",
        category: "undetermined",
        determination_reason: FmapClassificationService::NO_RULES_IN_FORCE,
        determined_at: Time.current
      )
    end
  end
end
