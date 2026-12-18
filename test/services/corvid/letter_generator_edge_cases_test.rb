# frozen_string_literal: true

require "test_helper"
require "yaml"
require_relative "letter_generator/letter_test_support"

# Issue #929: edge cases beyond the spec tests. Synthetic data only.
module Corvid
  class LetterGeneratorEdgeCasesTest < ActiveSupport::TestCase
    include LetterTestSupport

    setup { fill_citation_blocks! }
    teardown { clear_citation_overrides! }

    def authorized_referral(conditions: CONDITIONS)
      referral = create_letter_referral(status: "authorized")
      create_approved_review(referral, conditions: conditions)
      referral
    end

    test "conditions stored as a single string could not determine" do
      referral = authorized_referral(conditions: "SYNTHETIC CONDITION AS STRING")

      assert_could_not_determine { generate_letter(referral: referral, type: :authorization) }
    end

    test "conditions list that is empty or has a blank item could not determine" do
      [ [], [ "SYNTHETIC CONDITION ONE", "  " ], [ "SYNTHETIC CONDITION ONE", nil ] ].each_with_index do |list, index|
        referral = create_letter_referral(status: "authorized", referral_id: "rf_letters_cond_#{index}")
        create_approved_review(referral, conditions: list)

        assert_could_not_determine { generate_letter(referral: referral, type: :authorization) }
      end
    end

    test "multiple conditions are joined with semicolons" do
      letter = generate_letter(referral: authorized_referral, type: :authorization, recipient: :member)

      assert_includes letter.content, CONDITIONS.join("; ")
    end

    test "adapter NotImplementedError could not determine and does not chain the adapter error" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral)

      adapter.stub(:find_patient, ->(*) { raise NotImplementedError, "synthetic adapter detail" }) do
        error = assert_could_not_determine { generate_letter(referral: referral, type: :denial, recipient: :member) }
        refute_includes error.message, "synthetic adapter detail"
        assert_nil error.cause
      end
    end

    test "unicode line and paragraph separators in the reason are collapsed" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral, reason: "SYNTHETIC PART ONE\u2028SYNTHETIC PART TWO\u2029\u0085SYNTHETIC PART THREE")

      letter = generate_letter(referral: referral, type: :denial, recipient: :member)

      assert_includes letter.content, "SYNTHETIC PART ONE SYNTHETIC PART TWO SYNTHETIC PART THREE"
    end

    test "an unsaved referral could not determine" do
      referral = with_tenant(TENANT) do
        kase = Corvid::Case.create!(patient_identifier: PATIENT_ID, facility_identifier: FACILITY)
        Corvid::PrcReferral.new(case: kase, referral_identifier: REFERRAL_ID, facility_identifier: FACILITY,
          tenant_identifier: TENANT)
      end

      assert_could_not_determine { generate_letter(referral: referral, type: :denial) }
    end

    test "string type, nil rendered_at and unknown format are argument errors" do
      referral = create_letter_referral(status: "denied")

      assert_raises(ArgumentError) { generate_letter(referral: referral, type: "denial") }
      assert_raises(ArgumentError) { generate_letter(referral: referral, type: :denial, rendered_at: nil) }
      error = assert_raises(ArgumentError) { generate_letter(referral: referral, type: :denial, format: :txt) }
      refute_kind_of Corvid::LetterGenerator::UnsupportedFormatError, error
    end

    test "letter is a frozen minimal HTML document and to_yaml omits content" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral)

      letter = generate_letter(referral: referral, type: :denial, recipient: :provider)

      assert letter.frozen?
      assert letter.content.frozen?
      assert letter.content.start_with?("<!DOCTYPE html>")
      assert_includes letter.content, "<title>Denial letter</title>"
      assert_includes letter.content, "<p>"
      yaml = letter.to_yaml
      assert_no_phi(yaml)
      refute_includes yaml, CITATION_TEXT
      refute_includes yaml, SERVICE
      assert_equal %w[audit format recipient type], letter.as_json.keys.sort
    end

    test "an approved review after a modified one authorizes" do
      referral = create_letter_referral(status: "authorized")
      create_approved_review(referral, decision: "modified", committee_date: COMMITTEE_DATE - 1)
      create_approved_review(referral, committee_date: COMMITTEE_DATE)

      letter = generate_letter(referral: referral, type: :authorization, recipient: :member)

      assert_includes letter.content, AUTH_NUMBER
    end
  end
end
