# frozen_string_literal: true

require "test_helper"
require "json"
require_relative "letter_generator/letter_test_support"

# Issue #929: authorization and denial letters generated from PolicyTemplates.
# Happy paths, output shape, and the shipped library. Fail-closed cases are in
# test/services/corvid/letter_generator/*_test.rb.
module Corvid
  class LetterGeneratorTest < ActiveSupport::TestCase
    include LetterTestSupport

    setup { fill_citation_blocks! }
    teardown { clear_citation_overrides! }

    def assert_letter_shape(letter, type:, recipient:, template_key:)
      assert_instance_of Corvid::LetterGenerator::Letter, letter
      assert_equal type, letter.type
      assert_equal recipient, letter.recipient
      assert_equal :html, letter.format
      assert_equal "text/html", letter.content_type
      assert_kind_of String, letter.content
      assert_equal template_key, letter.audit["template_key"]
      assert_includes letter.content, CITATION_TEXT
      assert_includes letter.content, "2026-12-01", "letter_date comes from rendered_at"
    end

    def refute_estimated_cost(content)
      refute_includes content, "12345"
      refute_includes content, "12,345"
    end

    # 1
    test "authorization letter for the provider carries names, auth number, service and conditions" do
      referral = create_letter_referral(status: "authorized")
      create_approved_review(referral)

      letter = generate_letter(referral: referral, type: :authorization, recipient: :provider,
        facility: FACILITY)

      assert_letter_shape(letter, type: :authorization, recipient: :provider,
        template_key: "prc_authorization_letter_provider")
      assert_includes letter.content, PROVIDER_NAME
      assert_includes letter.content, PATIENT_NAME
      assert_includes letter.content, AUTH_NUMBER
      assert_includes letter.content, SERVICE
      CONDITIONS.each { |condition| assert_includes letter.content, condition }
    end

    # 2
    test "authorization letter for the member omits provider name, cost and referral identifier" do
      referral = create_letter_referral(status: "authorized")
      create_approved_review(referral)

      letter = generate_letter(referral: referral, type: :authorization, recipient: :member)

      assert_letter_shape(letter, type: :authorization, recipient: :member,
        template_key: "prc_authorization_letter_member")
      assert_includes letter.content, PATIENT_NAME
      assert_includes letter.content, AUTH_NUMBER
      assert_includes letter.content, SERVICE
      refute_includes letter.content, PROVIDER_NAME
      refute_includes letter.content, REFERRAL_ID
      refute_estimated_cost(letter.content)
    end

    # 3
    test "authorization with no committee review says None recorded for conditions" do
      referral = create_letter_referral(status: "authorized")

      letter = generate_letter(referral: referral, type: :authorization, recipient: :provider)

      assert_includes letter.content, "None recorded"
      assert_includes letter.content, AUTH_NUMBER
    end

    test "approved review with a blank conditions token says None recorded" do
      referral = create_letter_referral(status: "authorized")
      create_approved_review(referral, conditions: nil)

      letter = generate_letter(referral: referral, type: :authorization, recipient: :member)

      assert_includes letter.content, "None recorded"
    end

    # 4
    test "denial letter for the provider carries reason, instructions, dates and both names" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral)

      letter = generate_letter(referral: referral, type: :denial, recipient: :provider)

      assert_letter_shape(letter, type: :denial, recipient: :provider,
        template_key: "prc_denial_letter_provider")
      assert_includes letter.content, REASON
      assert_includes letter.content, INSTRUCTIONS
      assert_includes letter.content, "2026-11-20"
      assert_includes letter.content, "2027-01-19"
      assert_includes letter.content, PATIENT_NAME
      assert_includes letter.content, PROVIDER_NAME
      assert_includes letter.content, SERVICE
    end

    # 5
    test "denial letter for the member carries reason, instructions and deadline but not provider or cost" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral)

      letter = generate_letter(referral: referral, type: :denial, recipient: :member)

      assert_letter_shape(letter, type: :denial, recipient: :member,
        template_key: "prc_denial_letter_member")
      assert_includes letter.content, PATIENT_NAME
      assert_includes letter.content, REASON
      assert_includes letter.content, INSTRUCTIONS
      assert_includes letter.content, "2027-01-19"
      refute_includes letter.content, PROVIDER_NAME
      refute_estimated_cost(letter.content)
    end

    # 6
    test "multi-line denial reason and instructions generate with line breaks collapsed" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral,
        reason: "SYNTHETIC REASON LINE ONE\nSYNTHETIC REASON LINE TWO\r\nSYNTHETIC REASON LINE THREE",
        instructions: "SYNTHETIC STEP ONE\nSYNTHETIC STEP TWO")

      letter = generate_letter(referral: referral, type: :denial, recipient: :member)

      assert_includes letter.content, "SYNTHETIC REASON LINE ONE SYNTHETIC REASON LINE TWO"
      assert_includes letter.content, "SYNTHETIC REASON LINE TWO SYNTHETIC REASON LINE THREE"
      assert_includes letter.content, "SYNTHETIC STEP ONE SYNTHETIC STEP TWO"
    end

    # 7
    test "provider letter never includes another patient's name or reason" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral)
      other = create_letter_referral(status: "denied", patient_id: "pt-letters-002",
        patient_name: "Synthetic Member Bravo", referral_id: "rf_letters_002",
        authorization_number: "AUTH-SYN-0002")
      create_denied_review(other, reason: "SYNTHETIC BRAVO REASON ZETA",
        instructions: "SYNTHETIC BRAVO INSTRUCTIONS")

      letter = generate_letter(referral: referral, type: :denial, recipient: :provider)

      assert_includes letter.content, PATIENT_NAME
      assert_includes letter.content, REASON
      refute_includes letter.content, "Synthetic Member Bravo"
      refute_includes letter.content, "SYNTHETIC BRAVO REASON ZETA"
      refute_includes letter.content, "SYNTHETIC BRAVO INSTRUCTIONS"
    end

    # 8
    test "hostile display name is HTML-escaped in member and provider letters" do
      hostile = "Synthetic <script>alert(1)</script> Member"
      referral = create_letter_referral(status: "authorized", patient_name: hostile)

      %i[member provider].each do |recipient|
        letter = generate_letter(referral: referral, type: :authorization, recipient: recipient)

        assert_includes letter.content, "Synthetic &lt;script&gt;alert(1)&lt;/script&gt; Member"
        refute_includes letter.content, "<script"
      end
    end

    test "hostile denial reason is HTML-escaped" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral, reason: "SYNTHETIC REASON <img src=x onerror=alert(1)>")

      letter = generate_letter(referral: referral, type: :denial, recipient: :member)

      assert_includes letter.content, "SYNTHETIC REASON &lt;img"
      refute_includes letter.content, "<img"
    end

    # 9
    test "to_s, inspect, as_json and to_json never include letter text" do
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral)

      letter = generate_letter(referral: referral, type: :denial, recipient: :provider)

      [ letter.to_s, letter.inspect, letter.as_json.to_s, letter.to_json, JSON.generate(letter.as_json) ].each do |out|
        assert_no_phi(out)
        refute_includes out, CITATION_TEXT
        refute_includes out, SERVICE
      end
    end

    # 10
    test "shipped library has the four letter templates" do
      keys = Corvid::PolicyTemplates::Library.default.template_keys
      %w[
        prc_authorization_letter_member prc_authorization_letter_provider
        prc_denial_letter_member prc_denial_letter_provider
      ].each { |key| assert_includes keys, key }
    end

    test "shipped letter templates declare the required fields and citation blocks" do
      library = Corvid::PolicyTemplates::Library.default
      expected = {
        "prc_authorization_letter_provider" => %w[letter_date recipient_name patient_name
          authorization_number approved_service conditions],
        "prc_authorization_letter_member" => %w[letter_date recipient_name authorization_number
          approved_service conditions],
        "prc_denial_letter_provider" => %w[letter_date recipient_name patient_name requested_service
          decision_date denial_reason appeal_instructions appeal_deadline],
        "prc_denial_letter_member" => %w[letter_date recipient_name requested_service decision_date
          denial_reason appeal_instructions appeal_deadline]
      }
      expected.each do |key, fields|
        template = library.template(key)
        assert_equal fields.sort, template.required_fields.sort, key
        citation = key.start_with?("prc_denial") ? "prc_denial_appeal_rights" : "prc_authorization_letter"
        assert_equal citation, template.citation_block_key, key
      end
      assert library.citation_block("prc_authorization_letter").placeholder?
      assert library.citation_block("prc_denial_appeal_rights").placeholder?
    end

    test "with no site citation filled, generation could not determine" do
      clear_citation_overrides!
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral)

      assert_could_not_determine do
        generate_letter(referral: referral, type: :denial, recipient: :provider)
      end
    end

    test "error classes have the declared hierarchy and outcomes" do
      assert Corvid::LetterGenerator::Error < StandardError
      assert Corvid::LetterGenerator::CouldNotDetermineError < Corvid::LetterGenerator::Error
      assert Corvid::LetterGenerator::DeterminedNoError < Corvid::LetterGenerator::Error
      assert Corvid::LetterGenerator::UnsupportedFormatError < ArgumentError
    end
  end
end
