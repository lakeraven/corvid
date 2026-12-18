# frozen_string_literal: true

require "test_helper"
require_relative "letter_test_support"

# Issue #929: a denial letter without a specific reason or appeal
# instructions must not generate.
module Corvid
  class LetterGeneratorDenialFailClosedTest < ActiveSupport::TestCase
    include LetterTestSupport

    setup { fill_citation_blocks! }
    teardown { clear_citation_overrides! }

    def denied_referral_with_review
      referral = create_letter_referral(status: "denied")
      [ referral, create_denied_review(referral) ]
    end

    def generate_denial(referral, recipient: :provider)
      generate_letter(referral: referral, type: :denial, recipient: recipient)
    end

    # 11
    test "denied review with no rationale token could not determine" do
      referral, review = denied_referral_with_review
      review.update_columns(rationale_token: nil)

      assert_could_not_determine { generate_denial(referral) }
    end

    # 12
    test "rationale token not in the vault could not determine" do
      referral, review = denied_referral_with_review
      review.update_columns(rationale_token: "rn_synthetic_missing")

      assert_could_not_determine { generate_denial(referral) }
    end

    # 13
    test "blank or whitespace rationale text could not determine" do
      [ "", "   ", "\n\t " ].each_with_index do |text, index|
        referral = create_letter_referral(status: "denied", referral_id: "rf_letters_blank_#{index}")
        create_denied_review(referral, reason: text)

        assert_could_not_determine { generate_denial(referral, recipient: :member) }
      end
    end

    # 14
    test "denied review with no appeal instructions token could not determine" do
      referral, review = denied_referral_with_review
      review.update_columns(appeal_instructions_token: nil)

      assert_could_not_determine { generate_denial(referral) }
    end

    test "appeal instructions token not in the vault could not determine" do
      referral, review = denied_referral_with_review
      review.update_columns(appeal_instructions_token: "nt_synthetic_missing")

      assert_could_not_determine { generate_denial(referral, recipient: :member) }
    end

    test "blank appeal instructions text could not determine" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral, instructions: "  ")

      assert_could_not_determine { generate_denial(referral) }
    end

    # 15
    test "missing appeal deadline could not determine and is never defaulted" do
      referral, review = denied_referral_with_review
      review.update_columns(appeal_deadline: nil)

      assert_could_not_determine { generate_denial(referral, recipient: :member) }
    end

    # 16
    test "denied referral with no committee review could not determine" do
      referral = create_letter_referral(status: "denied")

      assert_could_not_determine { generate_denial(referral) }
    end

    test "denied referral with only a pending review could not determine" do
      referral = create_letter_referral(status: "denied")
      with_tenant(TENANT) do
        Corvid::CommitteeReview.create!(prc_referral: referral, facility_identifier: FACILITY,
          committee_date: COMMITTEE_DATE, decision: "pending")
      end

      assert_could_not_determine { generate_denial(referral) }
    end

    # 17
    test "denied referral whose latest finalized review is approved could not determine" do
      referral, _review = denied_referral_with_review
      create_approved_review(referral, committee_date: COMMITTEE_DATE + 1)

      assert_could_not_determine { generate_denial(referral) }
    end

    test "latest review wins by committee date, then id" do
      referral = create_letter_referral(status: "denied")
      create_approved_review(referral, committee_date: COMMITTEE_DATE - 5)
      create_denied_review(referral, reason: "SYNTHETIC EARLIER DENIAL REASON", committee_date: COMMITTEE_DATE)
      create_denied_review(referral, committee_date: COMMITTEE_DATE)

      letter = generate_denial(referral)

      assert_includes letter.content, REASON
      refute_includes letter.content, "SYNTHETIC EARLIER DENIAL REASON"
    end

    # 18
    test "denial letter for an authorized referral is determined no" do
      referral = create_letter_referral(status: "authorized")
      create_approved_review(referral)

      assert_determined_no { generate_denial(referral) }
    end

    test "denial letter for a referral still in committee review is determined no" do
      referral = create_letter_referral(status: "committee_review")

      assert_determined_no { generate_denial(referral, recipient: :member) }
    end

    # 19
    test "adapter fetch_text raising could not determine, not the raw adapter error" do
      referral, _review = denied_referral_with_review

      adapter.stub(:fetch_text, ->(*) { raise "synthetic vault outage" }) do
        error = assert_could_not_determine { generate_denial(referral) }
        refute_includes error.message, "synthetic vault outage"
      end
    end
  end
end
