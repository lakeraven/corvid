# frozen_string_literal: true

require "test_helper"
require_relative "../../support/opaque_token_samples"

module Corvid
  # #705, build seat: the shape of a caller's evidence entry at the service
  # boundary, beyond the ref itself. An entry carries supports and ref and
  # nothing else; a blank ref is still dropped (it backs nothing) and is never
  # stored.
  class FmapClassificationCallerEntriesTest < ActiveSupport::TestCase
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

    test "classify raises on an entry with an extra key, without repeating it" do
      [
        { "supports" => "aian_status", "ref" => S::EVIDENCE_TOKEN, "note" => "SYNTHETIC NOTE 001" },
        { supports: "aian_status", ref: S::EVIDENCE_TOKEN, note: "SYNTHETIC NOTE 001" }
      ].each do |entry|
        error = assert_raises(ArgumentError) do
          FmapClassificationService.classify(**classify_opts, evidence_refs: [ entry ])
        end
        refute_includes error.message, "SYNTHETIC NOTE 001"
      end
    end

    test "classify raises on an entry that names the same key twice" do
      assert_raises(ArgumentError) do
        FmapClassificationService.classify(
          **classify_opts,
          evidence_refs: [ { "supports" => "aian_status", "ref" => S::EVIDENCE_TOKEN, ref: "SYNTHETIC EVIDENCE 001" } ]
        )
      end
    end

    test "classify accepts symbol keys and returns string-keyed evidence" do
      result = FmapClassificationService.classify(
        **classify_opts, evidence_refs: [ { supports: "aian_status", ref: S::EVIDENCE_TOKEN } ]
      )
      assert_equal "fmap_100_uio", result.category
      assert_equal [ { "supports" => "aian_status", "ref" => S::EVIDENCE_TOKEN } ], result.evidence_refs
    end

    test "a blank ref backs nothing and is never stored" do
      [ "", "   ", nil ].each_with_index do |ref, index|
        determination = FmapClassificationService.classify!(
          encounter_identifier: "enc_example_blank_#{index}", **classify_opts,
          evidence_refs: [ { "supports" => "aian_status", "ref" => ref } ]
        )
        assert_equal [], determination.reload.evidence_refs
        refute_equal "fmap_100_uio", determination.category, "a blank ref must not buy 100 percent"
      end
    end

    test "the model refuses a blank ref written directly" do
      [ "", "   " ].each do |ref|
        determination = FmapDetermination.new(
          encounter_identifier: "enc_example_blank_direct",
          date_of_service: Date.new(2022, 6, 1),
          jurisdiction: "XA",
          category: "undetermined",
          determination_reason: FmapClassificationService::NO_RULES_IN_FORCE,
          determined_at: Time.current,
          evidence_refs: [ { "supports" => "aian_status", "ref" => ref } ]
        )
        refute determination.valid?
        assert determination.errors[:evidence_refs].any?
      end
    end

    test "OpaqueToken refuses a string it cannot match instead of raising" do
      invalid_utf8 = "dc_#{S::BODY}\xFF".dup.force_encoding(Encoding::UTF_8)
      utf16 = "dc_#{S::BODY}".encode(Encoding::UTF_16LE)
      [ invalid_utf8, utf16 ].each do |value|
        assert_equal false, Corvid::OpaqueToken.vault_token?(value)
        assert_equal false, Corvid::OpaqueToken.claim_identifier?(value)
        assert_equal false, Corvid::OpaqueToken.practitioner_token?(value)
      end
    end

    private

    def classify_opts
      { date_of_service: Date.new(2022, 6, 1), jurisdiction: "XA", facility_authority: @uio, aian_verified: true }
    end
  end
end
