# frozen_string_literal: true

require "test_helper"
require_relative "letter_test_support"

# Issue #929: authorization letters only for referrals the record shows as
# authorized, with an authorization number and readable conditions.
module Corvid
  class LetterGeneratorAuthorizationFailClosedTest < ActiveSupport::TestCase
    include LetterTestSupport

    setup { fill_citation_blocks! }
    teardown { clear_citation_overrides! }

    def generate_authorization(referral, recipient: :provider)
      generate_letter(referral: referral, type: :authorization, recipient: recipient)
    end

    # 20
    test "authorization letter for a denied referral is determined no" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral)

      assert_determined_no { generate_authorization(referral) }
    end

    test "authorization letter for a referral in committee review is determined no" do
      referral = create_letter_referral(status: "committee_review")

      assert_determined_no { generate_authorization(referral, recipient: :member) }
    end

    # 21
    test "blank authorization number could not determine" do
      [ nil, "", "   " ].each_with_index do |number, index|
        referral = create_letter_referral(status: "authorized", referral_id: "rf_letters_auth_#{index}")
        referral.update_columns(authorization_number: number)

        assert_could_not_determine { generate_authorization(referral) }
      end
    end

    # 22
    test "latest finalized review modified is determined no" do
      referral = create_letter_referral(status: "authorized")
      create_approved_review(referral, decision: "modified")

      assert_determined_no { generate_authorization(referral) }
    end

    test "authorized referral whose latest finalized review is denied could not determine" do
      referral = create_letter_referral(status: "authorized")
      create_approved_review(referral, committee_date: COMMITTEE_DATE - 1)
      create_denied_review(referral, committee_date: COMMITTEE_DATE)

      assert_could_not_determine { generate_authorization(referral) }
    end

    # 23
    test "conditions token not in the vault could not determine" do
      referral = create_letter_referral(status: "authorized")
      review = create_approved_review(referral)
      review.update_columns(conditions_token: "cn_synthetic_missing")

      assert_could_not_determine { generate_authorization(referral) }
    end

    test "conditions fetch raising could not determine" do
      referral = create_letter_referral(status: "authorized")
      create_approved_review(referral)

      adapter.stub(:fetch_text, ->(*) { raise "synthetic vault outage" }) do
        error = assert_could_not_determine { generate_authorization(referral, recipient: :member) }
        refute_includes error.message, "synthetic vault outage"
      end
    end
  end
end
