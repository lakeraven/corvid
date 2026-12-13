# frozen_string_literal: true

require "test_helper"
require_relative "../../support/opaque_token_samples"

module Corvid
  # Red-first spec for issue #705 on FmapDetermination: claim_reference becomes
  # claim_identifier (ADR 0001) and holds only an opaque identifier; every
  # evidence ref is a vault token (ADR 0003). Anything else is refused and
  # never stored, and the refusal never repeats the rejected value.
  class FmapDeterminationTokenColumnsTest < ActiveSupport::TestCase
    S = OpaqueTokenSamples
    TENANT = "tnt_example"

    setup do
      Corvid::TenantContext.current_tenant_identifier = TENANT
      FmapRuleLoader.load_defaults!
      @uio = FacilityAuthority.create!(
        facility_identifier: "fac_uio_example",
        authority_type: "uio",
        effective_on: Date.new(2020, 1, 1)
      )
    end

    # ---- claim_identifier -------------------------------------------------

    test "the claim column is claim_identifier, not claim_reference" do
      assert_includes FmapDetermination.column_names, "claim_identifier"
      refute_includes FmapDetermination.column_names, "claim_reference"
    end

    test "claim_identifier is a nullable string column" do
      column = FmapDetermination.columns_hash.fetch("claim_identifier")
      assert_equal :string, column.type
      assert column.null
    end

    test "there is no claim_reference alias on the model" do
      determination = FmapDetermination.new(undetermined_attrs)
      refute determination.respond_to?(:claim_reference)
      refute determination.respond_to?(:claim_reference=)
      assert_raises(ActiveModel::UnknownAttributeError) do
        FmapDetermination.new(undetermined_attrs(claim_reference: S::ENGINE_CLAIM_IDENTIFIER))
      end
    end

    test "a nil claim_identifier is valid and the row is unclaimed" do
      determination = FmapDetermination.create!(undetermined_attrs(claim_identifier: nil))
      assert_nil determination.reload.claim_identifier
      refute determination.claimed?
    end

    test "claim_identifier accepts a vault token" do
      determination = FmapDetermination.create!(undetermined_attrs(claim_identifier: S::VAULT_CLAIM_TOKEN))
      assert_equal S::VAULT_CLAIM_TOKEN, determination.reload.claim_identifier
      assert determination.claimed?
    end

    test "claim_identifier accepts the engine claim identifier" do
      determination = FmapDetermination.create!(undetermined_attrs(claim_identifier: S::ENGINE_CLAIM_IDENTIFIER))
      assert_equal S::ENGINE_CLAIM_IDENTIFIER, determination.reload.claim_identifier
      assert determination.claimed?
    end

    test "claim_identifier accepts the identifier the mock adapter issues" do
      issued = Corvid.adapter.submit_claim({})[:claim_identifier]
      determination = FmapDetermination.create!(undetermined_attrs(claim_identifier: issued))
      assert_equal issued, determination.reload.claim_identifier
    end

    S::NOT_CLAIM_IDENTIFIERS.each do |label, value|
      test "claim_identifier refuses #{label} and stores nothing" do
        determination = FmapDetermination.new(undetermined_attrs(claim_identifier: value))

        refute determination.valid?, "expected #{label} to be refused"
        assert determination.errors[:claim_identifier].any?, "expected an error on claim_identifier"
        assert_no_echo determination, value
        refute determination.save
        assert_raises(ActiveRecord::RecordInvalid) { determination.save! }
        assert_equal 0, FmapDetermination.unscoped.count
      end
    end

    test "a blank claim_identifier is refused, not silently stored as nil" do
      determination = FmapDetermination.new(undetermined_attrs(claim_identifier: ""))
      refute determination.valid?
      assert determination.errors[:claim_identifier].any?
      assert_equal "", determination.claim_identifier, "the model must not rewrite the value it refuses"
    end

    test "an unclaimed row can be claimed later, by a valid identifier only" do
      determination = FmapDetermination.create!(undetermined_attrs)

      refute determination.update(claim_identifier: "SYNTHETIC CLAIM 001")
      assert determination.errors[:claim_identifier].any?
      assert_no_echo determination, "SYNTHETIC CLAIM 001"
      assert_nil determination.reload.claim_identifier

      determination.update!(claim_identifier: S::ENGINE_CLAIM_IDENTIFIER)
      assert determination.reload.claimed?
    end

    test "a claimed row refuses a change to a decided field" do
      determination = claimed_determination

      determination.category = "non_medicaid"
      refute determination.valid?
      assert_raises(ActiveRecord::RecordInvalid) { determination.save! }
      assert_equal "fmap_100_uio", determination.reload.category
    end

    test "a claimed row refuses clearing its claim_identifier" do
      determination = claimed_determination

      refute determination.update(claim_identifier: nil)
      assert determination.errors.any?
      assert_equal S::ENGINE_CLAIM_IDENTIFIER, determination.reload.claim_identifier
      assert determination.claimed?
    end

    test "a claimed row refuses repointing its claim_identifier" do
      determination = claimed_determination

      refute determination.update(claim_identifier: S::VAULT_CLAIM_TOKEN)
      assert_equal S::ENGINE_CLAIM_IDENTIFIER, determination.reload.claim_identifier
    end

    test "the immutability error does not echo free text written to a claimed row" do
      determination = claimed_determination

      refute determination.update(claim_identifier: "SYNTHETIC CLAIM 002")
      assert_no_echo determination, "SYNTHETIC CLAIM 002"
      assert_equal S::ENGINE_CLAIM_IDENTIFIER, determination.reload.claim_identifier
    end

    test "supersede_with! still appends a correction to a claimed row" do
      determination = claimed_determination

      correction = determination.supersede_with!(rule_key: "us-regular")

      assert correction.persisted?
      assert_equal correction.id, determination.reload.superseded_by_id
      assert_equal "fmap_100_uio", determination.category
      assert_equal S::ENGINE_CLAIM_IDENTIFIER, determination.claim_identifier
      assert_nil correction.claim_identifier, "a correction does not inherit the claim"
    end

    # ---- evidence_refs ----------------------------------------------------

    test "evidence_refs holds typed vault-token entries, given with string keys, and nothing else" do
      determination = FmapDetermination.create!(
        undetermined_attrs(evidence_refs: [ evidence(S::EVIDENCE_TOKEN), evidence(S::OTHER_EVIDENCE_TOKEN) ])
      )
      assert_equal [ evidence(S::EVIDENCE_TOKEN), evidence(S::OTHER_EVIDENCE_TOKEN) ],
                   determination.reload.evidence_refs

      assert_evidence_refused [ { "supports" => "aian_status", "ref" => "SYNTHETIC EVIDENCE 001" } ],
                              echo: "SYNTHETIC EVIDENCE 001"
    end

    test "evidence_refs holds typed vault-token entries, given with symbol keys, and nothing else" do
      determination = FmapDetermination.create!(
        undetermined_attrs(evidence_refs: [ { supports: "aian_status", ref: S::EVIDENCE_TOKEN } ])
      )
      assert_equal [ evidence(S::EVIDENCE_TOKEN) ], determination.reload.evidence_refs

      assert_evidence_refused [ { supports: "aian_status", ref: "SYNTHETIC EVIDENCE 001" } ],
                              echo: "SYNTHETIC EVIDENCE 001"
      assert_evidence_refused [ { supports: :aian_status, ref: :"SYNTHETIC EVIDENCE 001" } ],
                              echo: "SYNTHETIC EVIDENCE 001"
    end

    S::NOT_VAULT_TOKENS.each do |label, value|
      test "an evidence ref that is #{label} is refused and the row is not stored" do
        assert_evidence_refused [ evidence(value) ], echo: value
      end
    end

    test "an engine claim identifier is not a valid evidence ref" do
      assert_evidence_refused [ evidence(S::ENGINE_CLAIM_IDENTIFIER) ]
    end

    test "one bad ref among good ones refuses the whole write" do
      assert_evidence_refused [ evidence(S::EVIDENCE_TOKEN), evidence("SYNTHETIC EVIDENCE 001") ],
                              echo: "SYNTHETIC EVIDENCE 001"
    end

    test "a non-hash evidence element is refused" do
      assert_evidence_refused [ S::EVIDENCE_TOKEN ]
      assert_evidence_refused [ "SYNTHETIC EVIDENCE 001" ], echo: "SYNTHETIC EVIDENCE 001"
      assert_evidence_refused [ [ "aian_status", S::EVIDENCE_TOKEN ] ]
      assert_evidence_refused [ nil ]
      assert_evidence_refused [ 456 ]
    end

    test "an evidence element with an extra key is refused" do
      assert_evidence_refused [ evidence(S::EVIDENCE_TOKEN).merge("note" => "SYNTHETIC NOTE 001") ],
                              echo: "SYNTHETIC NOTE 001"
      assert_evidence_refused [ { supports: "aian_status", ref: S::EVIDENCE_TOKEN, note: "SYNTHETIC NOTE 001" } ],
                              echo: "SYNTHETIC NOTE 001"
    end

    test "an evidence element with a missing or nil ref is refused" do
      assert_evidence_refused [ { "supports" => "aian_status" } ]
      assert_evidence_refused [ { "supports" => "aian_status", "ref" => nil } ]
      assert_evidence_refused [ { "ref" => S::EVIDENCE_TOKEN } ]
      assert_evidence_refused [ {} ]
    end

    test "an evidence element with a non-string ref is refused" do
      assert_evidence_refused [ { "supports" => "aian_status", "ref" => 123_456 } ], echo: "123456"
      assert_evidence_refused [ { "supports" => "aian_status", "ref" => [ S::EVIDENCE_TOKEN ] } ]
      assert_evidence_refused [ { "supports" => "aian_status", "ref" => { "token" => S::EVIDENCE_TOKEN } } ]
      assert_evidence_refused [ { "supports" => "aian_status", "ref" => true } ]
      assert_evidence_refused [ { supports: "aian_status", ref: S::EVIDENCE_TOKEN.to_sym } ]
    end

    test "an evidence element with an unknown supports kind is refused" do
      assert_evidence_refused [ { "supports" => "synthetic_kind", "ref" => S::EVIDENCE_TOKEN } ],
                              echo: "synthetic_kind"
      assert_evidence_refused [ { "supports" => "received_through", "ref" => S::EVIDENCE_TOKEN } ]
      assert_evidence_refused [ { "supports" => "AIAN_STATUS", "ref" => S::EVIDENCE_TOKEN } ]
      assert_evidence_refused [ { "supports" => nil, "ref" => S::EVIDENCE_TOKEN } ]
      assert_evidence_refused [ { "supports" => "", "ref" => S::EVIDENCE_TOKEN } ]
    end

    test "an evidence_refs value that is not a list is refused, and an empty list is accepted" do
      assert FmapDetermination.new(undetermined_attrs(evidence_refs: [])).valid?
      assert_evidence_refused evidence(S::EVIDENCE_TOKEN)
      assert_evidence_refused "SYNTHETIC EVIDENCE 001", echo: "SYNTHETIC EVIDENCE 001"
    end

    test "the evidence check runs for every category, not only the 100 percent tiers" do
      regular = FmapRule.find_by!(rule_key: "us-regular")
      determination = FmapDetermination.new(
        undetermined_attrs(
          jurisdiction: "US", category: regular.category, rule_key: regular.rule_key,
          fmap_percent: regular.fmap_percent, rule_citations: [ regular.statutory_citation ],
          determination_reason: nil, evidence_refs: [ evidence("SYNTHETIC EVIDENCE 001") ]
        )
      )

      refute determination.valid?
      assert determination.errors[:evidence_refs].any?
      assert_no_echo determination, "SYNTHETIC EVIDENCE 001"
      assert_equal 0, FmapDetermination.unscoped.count
    end

    test "writing a non-token ref to a stored row is refused and the stored refs stay" do
      determination = FmapDetermination.create!(undetermined_attrs(evidence_refs: [ evidence(S::EVIDENCE_TOKEN) ]))

      refute determination.update(evidence_refs: [ evidence("SYNTHETIC EVIDENCE 001") ])
      assert determination.errors[:evidence_refs].any?
      assert_no_echo determination, "SYNTHETIC EVIDENCE 001"
      assert_equal [ evidence(S::EVIDENCE_TOKEN) ], determination.reload.evidence_refs
    end

    test "supersede_with! refuses a non-token ref and appends nothing" do
      original = FmapDetermination.create!(undetermined_attrs(evidence_refs: [ evidence(S::EVIDENCE_TOKEN) ]))

      error = assert_raises(ActiveRecord::RecordInvalid) do
        original.supersede_with!(evidence_refs: [ evidence("SYNTHETIC EVIDENCE 001") ])
      end

      refute_includes error.message, "SYNTHETIC EVIDENCE 001"
      assert error.record.errors[:evidence_refs].any?
      assert_nil original.reload.superseded_by_id
      assert_equal 1, FmapDetermination.unscoped.count

      correction = original.supersede_with!(evidence_refs: [ evidence(S::OTHER_EVIDENCE_TOKEN) ])
      assert_equal [ evidence(S::OTHER_EVIDENCE_TOKEN) ], correction.reload.evidence_refs
      assert_equal [ evidence(S::EVIDENCE_TOKEN) ], original.reload.evidence_refs
    end

    private

    def undetermined_attrs(**extra)
      {
        encounter_identifier: "enc_example_#{SecureRandom.hex(4)}",
        date_of_service: Date.new(2022, 6, 1),
        jurisdiction: "XA",
        category: "undetermined",
        determination_reason: FmapClassificationService::NO_RULES_IN_FORCE,
        determined_at: Time.current
      }.merge(extra)
    end

    def evidence(ref)
      { "supports" => "aian_status", "ref" => ref }
    end

    def claimed_determination
      FmapClassificationService.classify!(
        encounter_identifier: "enc_example_claimed",
        date_of_service: Date.new(2022, 6, 1),
        jurisdiction: "XA",
        facility_authority: @uio,
        aian_verified: true,
        evidence_refs: [ evidence(S::EVIDENCE_TOKEN) ],
        claim_identifier: S::ENGINE_CLAIM_IDENTIFIER
      )
    end

    def assert_evidence_refused(refs, echo: nil)
      before = FmapDetermination.unscoped.count
      determination = FmapDetermination.new(undetermined_attrs(evidence_refs: refs))

      refute determination.valid?, "expected evidence_refs #{refs.class} to be refused"
      assert determination.errors[:evidence_refs].any?, "expected an error on evidence_refs"
      assert_no_echo determination, echo if echo
      refute determination.save
      assert_equal before, FmapDetermination.unscoped.count, "a refused write must not be stored"
    end

    def assert_no_echo(record, value)
      fragment = S.echoable(value)
      return if fragment.nil?

      record.errors.full_messages.each do |message|
        refute_includes message, fragment, "a validation message must not repeat the rejected value"
      end
    end
  end
end
