# frozen_string_literal: true

require "test_helper"
require_relative "../../support/opaque_token_samples"

module Corvid
  # Red-first spec for issue #705 at the service boundary: classification
  # refuses an evidence ref that is not a vault token before it decides
  # anything, and classify! takes the claim as claim_identifier.
  class FmapClassificationTokenRefsTest < ActiveSupport::TestCase
    S = OpaqueTokenSamples

    setup do
      Corvid::TenantContext.current_tenant_identifier = "tnt_example"
      FmapRuleLoader.load_defaults!
      @uio = FacilityAuthority.create!(
        facility_identifier: "fac_uio_example",
        authority_type: "uio",
        effective_on: Date.new(2020, 1, 1)
      )
    end

    test "classify keeps a vault-token ref as the evidence chain and refuses a look-alike" do
      result = FmapClassificationService.classify(**classify_opts, evidence_refs: [ evidence(S::EVIDENCE_TOKEN) ])

      assert_equal "fmap_100_uio", result.category
      assert_equal [ evidence(S::EVIDENCE_TOKEN) ], result.evidence_refs

      assert_raises(ArgumentError) do
        FmapClassificationService.classify(**classify_opts, evidence_refs: [ evidence(S::EVIDENCE_TOKEN.downcase) ])
      end
    end

    S::NOT_VAULT_TOKENS.except("empty string", "blank string").each do |label, value|
      test "classify raises on an evidence ref that is #{label}" do
        error = assert_raises(ArgumentError) do
          FmapClassificationService.classify(**classify_opts, evidence_refs: [ evidence(value) ])
        end
        assert_no_echo error, value
      end
    end

    test "classify raises on an engine claim identifier used as an evidence ref" do
      assert_raises(ArgumentError) do
        FmapClassificationService.classify(**classify_opts, evidence_refs: [ evidence(S::ENGINE_CLAIM_IDENTIFIER) ])
      end
    end

    test "classify raises on a non-string ref" do
      [ 123_456, [ S::EVIDENCE_TOKEN ], { "token" => S::EVIDENCE_TOKEN }, S::EVIDENCE_TOKEN.to_sym ].each do |ref|
        error = assert_raises(ArgumentError, "expected a #{ref.class} ref to be refused") do
          FmapClassificationService.classify(**classify_opts, evidence_refs: [ evidence(ref) ])
        end
        refute_includes error.message, "123456"
      end
    end

    test "classify raises when one ref among several is not a token" do
      error = assert_raises(ArgumentError) do
        FmapClassificationService.classify(
          **classify_opts,
          evidence_refs: [ evidence(S::EVIDENCE_TOKEN), evidence("SYNTHETIC EVIDENCE 001") ]
        )
      end
      refute_includes error.message, "SYNTHETIC EVIDENCE 001"
    end

    test "classify raises on a non-token ref even when the tier needs no evidence" do
      error = assert_raises(ArgumentError) do
        FmapClassificationService.classify(
          date_of_service: Date.new(2024, 6, 1), jurisdiction: "XA", aian_verified: false,
          evidence_refs: [ evidence("SYNTHETIC EVIDENCE 001") ]
        )
      end
      refute_includes error.message, "SYNTHETIC EVIDENCE 001"
    end

    test "classify! raises on a non-token ref and creates no row" do
      error = assert_raises(ArgumentError) do
        FmapClassificationService.classify!(
          encounter_identifier: "enc_example_30", **classify_opts,
          evidence_refs: [ evidence("SYNTHETIC EVIDENCE 001") ]
        )
      end

      refute_includes error.message, "SYNTHETIC EVIDENCE 001"
      assert_equal 0, FmapDetermination.unscoped.count
    end

    test "classify! never downgrades a non-token ref into a stored regular row" do
      assert_raises(ArgumentError) do
        FmapClassificationService.classify!(
          encounter_identifier: "enc_example_31", **classify_opts,
          evidence_refs: [ evidence("attestation:tok_example_aian") ]
        )
      end
      assert_empty FmapDetermination.unscoped.for_encounter("enc_example_31")
    end

    test "classify! stores the claim under claim_identifier" do
      determination = FmapClassificationService.classify!(
        encounter_identifier: "enc_example_32", **classify_opts,
        evidence_refs: [ evidence(S::EVIDENCE_TOKEN) ],
        claim_identifier: S::ENGINE_CLAIM_IDENTIFIER
      )

      assert_equal S::ENGINE_CLAIM_IDENTIFIER, determination.reload.claim_identifier
      assert determination.claimed?
      assert_equal [ evidence(S::EVIDENCE_TOKEN) ], determination.evidence_refs
    end

    test "classify! accepts a vault token as the claim identifier" do
      determination = FmapClassificationService.classify!(
        encounter_identifier: "enc_example_33", **classify_opts,
        evidence_refs: [ evidence(S::EVIDENCE_TOKEN) ],
        claim_identifier: S::VAULT_CLAIM_TOKEN
      )
      assert_equal S::VAULT_CLAIM_TOKEN, determination.reload.claim_identifier
    end

    test "classify! leaves the row unclaimed when no claim identifier is given" do
      determination = FmapClassificationService.classify!(
        encounter_identifier: "enc_example_34", **classify_opts,
        evidence_refs: [ evidence(S::EVIDENCE_TOKEN) ]
      )
      assert_nil determination.reload.claim_identifier
      refute determination.claimed?
    end

    test "classify! no longer takes claim_reference" do
      error = assert_raises(ArgumentError) do
        FmapClassificationService.classify!(
          encounter_identifier: "enc_example_35", **classify_opts,
          evidence_refs: [ evidence(S::EVIDENCE_TOKEN) ],
          claim_reference: S::ENGINE_CLAIM_IDENTIFIER
        )
      end

      assert_match(/unknown keyword/, error.message)
      assert_match(/claim_reference/, error.message)
      assert_equal 0, FmapDetermination.unscoped.count
    end

    test "classify! refuses a claim identifier that is not an opaque identifier and stores nothing" do
      [ "clm_example_1", "SYNTHETIC CLAIM 001", "" ].each do |value|
        error = assert_raises(ActiveRecord::RecordInvalid, ArgumentError) do
          FmapClassificationService.classify!(
            encounter_identifier: "enc_example_36", **classify_opts,
            evidence_refs: [ evidence(S::EVIDENCE_TOKEN) ],
            claim_identifier: value
          )
        end
        refute_match(/unknown keyword/, error.message, "claim_identifier: must be an accepted keyword")
        assert_no_echo error, value
        assert_equal 0, FmapDetermination.unscoped.count
      end
    end

    private

    def classify_opts
      { date_of_service: Date.new(2022, 6, 1), jurisdiction: "XA", facility_authority: @uio, aian_verified: true }
    end

    def evidence(ref)
      { "supports" => "aian_status", "ref" => ref }
    end

    def assert_no_echo(error, value)
      fragment = S.echoable(value)
      return if fragment.nil?

      refute_includes error.message, fragment, "the error must not repeat the rejected value"
    end
  end
end
