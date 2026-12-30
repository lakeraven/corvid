# frozen_string_literal: true

require "test_helper"
require_relative "letter_test_support"

# Issue #929: referral, recipient and tenant data fail closed; arguments
# outside this slice are refused.
module Corvid
  class LetterGeneratorScopeAndArgumentsTest < ActiveSupport::TestCase
    include LetterTestSupport

    setup { fill_citation_blocks! }
    teardown { clear_citation_overrides! }

    def denied_referral
      referral = create_letter_referral(status: "denied")
      create_denied_review(referral)
      referral
    end

    # 24
    test "nil referral could not determine" do
      %i[authorization denial].each do |type|
        assert_could_not_determine { generate_letter(referral: nil, type: type) }
      end
    end

    # 25
    test "service request not found in the adapter could not determine" do
      referral = denied_referral
      referral.update_columns(referral_identifier: "rf_letters_unknown")

      assert_could_not_determine { generate_letter(referral: referral, type: :denial) }
    end

    # 26
    test "service request for a different patient could not determine" do
      referral = denied_referral
      adapter.add_referral(REFERRAL_ID, patient_identifier: "pt-letters-999", status: "denied",
        service_requested: SERVICE, requesting_provider_identifier: PROVIDER_ID)

      assert_could_not_determine { generate_letter(referral: referral, type: :denial, recipient: :member) }
    end

    # 27
    test "blank service requested could not determine" do
      referral = create_letter_referral(status: "authorized")
      adapter.add_referral(REFERRAL_ID, patient_identifier: PATIENT_ID, status: "authorized",
        service_requested: "  ", requesting_provider_identifier: PROVIDER_ID)

      assert_could_not_determine { generate_letter(referral: referral, type: :authorization) }
    end

    # 28
    test "member recipient not found could not determine" do
      referral = denied_referral
      adapter.instance_variable_get(:@patients).delete(PATIENT_ID)

      assert_could_not_determine { generate_letter(referral: referral, type: :denial, recipient: :member) }
    end

    test "provider letter with patient not found could not determine" do
      referral = denied_referral
      adapter.instance_variable_get(:@patients).delete(PATIENT_ID)

      assert_could_not_determine { generate_letter(referral: referral, type: :denial, recipient: :provider) }
    end

    test "provider recipient with no requesting provider identifier could not determine" do
      referral = denied_referral
      [ nil, "" ].each do |provider_id|
        adapter.add_referral(REFERRAL_ID, patient_identifier: PATIENT_ID, status: "denied",
          service_requested: SERVICE, requesting_provider_identifier: provider_id)

        assert_could_not_determine { generate_letter(referral: referral, type: :denial, recipient: :provider) }
      end
    end

    test "provider recipient not found could not determine" do
      referral = denied_referral
      adapter.add_referral(REFERRAL_ID, patient_identifier: PATIENT_ID, status: "denied",
        service_requested: SERVICE, requesting_provider_identifier: "pr-letters-unknown")

      assert_could_not_determine { generate_letter(referral: referral, type: :denial, recipient: :provider) }
    end

    test "blank recipient display names could not determine" do
      referral = denied_referral
      adapter.add_patient(PATIENT_ID, display_name: "  ")
      assert_could_not_determine { generate_letter(referral: referral, type: :denial, recipient: :member) }

      adapter.add_patient(PATIENT_ID, display_name: PATIENT_NAME)
      adapter.add_practitioner(PROVIDER_ID, display_name: "")
      assert_could_not_determine { generate_letter(referral: referral, type: :denial, recipient: :provider) }
    end

    # 29
    test "nil or empty tenant raises MissingTenantContextError" do
      referral = denied_referral
      [ nil, "" ].each do |tenant|
        assert_raises(Corvid::MissingTenantContextError) do
          generate_letter(referral: referral, type: :denial, tenant: tenant)
        end
      end
    end

    # 30
    test "referral belonging to another tenant raises CrossTenantAccessError" do
      referral = create_letter_referral(status: "denied", tenant: OTHER_TENANT)
      create_denied_review(referral, tenant: OTHER_TENANT)

      assert_raises(Corvid::CrossTenantAccessError) do
        generate_letter(referral: referral, type: :denial)
      end
    end

    # 31
    test "conflicting ambient tenant raises CrossTenantAccessError" do
      referral = denied_referral

      assert_raises(Corvid::CrossTenantAccessError) do
        Corvid::TenantContext.with_tenant(OTHER_TENANT) do
          generate_letter(referral: referral, type: :denial)
        end
      end
    end

    # 32
    test "denied review stored under another tenant is ignored" do
      referral = create_letter_referral(status: "denied")
      review = create_denied_review(referral)
      review.update_columns(tenant_identifier: OTHER_TENANT)

      assert_could_not_determine { generate_letter(referral: referral, type: :denial) }
    end

    # 33
    test "facility that differs from the referral facility raises CrossTenantAccessError" do
      referral = denied_referral

      assert_raises(Corvid::CrossTenantAccessError) do
        generate_letter(referral: referral, type: :denial, facility: OTHER_FACILITY)
      end
    end

    # 34
    test "an injected adapter is the only adapter used" do
      injected = Corvid::Adapters::MockAdapter.new
      referral = create_letter_referral(status: "denied", into: injected)
      create_denied_review(referral, into: injected)
      Corvid.configure { |c| c.adapter = Corvid::Adapters::MockAdapter.new }

      letter = generate_letter(referral: referral, type: :denial, recipient: :provider, adapter: injected)

      assert_includes letter.content, PATIENT_NAME
      assert_includes letter.content, PROVIDER_NAME
      assert_includes letter.content, REASON
      assert_includes letter.content, INSTRUCTIONS
    end

    # 35: every assert_could_not_determine / assert_determined_no above also
    # checks the message carries no PHI; this states it for cases 11, 16, 28.
    test "error messages carry no patient name or reason text" do
      referral = create_letter_referral(status: "denied")
      review = create_denied_review(referral)
      review.update_columns(rationale_token: nil)
      messages = []
      messages << assert_could_not_determine { generate_letter(referral: referral, type: :denial) }.message

      with_tenant(TENANT) { review.destroy! }
      messages << assert_could_not_determine { generate_letter(referral: referral, type: :denial) }.message

      create_denied_review(referral)
      adapter.instance_variable_get(:@patients).delete(PATIENT_ID)
      messages << assert_could_not_determine {
        generate_letter(referral: referral, type: :denial, recipient: :member)
      }.message

      messages.each do |message|
        refute_includes message, PATIENT_NAME
        refute_includes message, REASON
      end
    end

    # 36
    test "pdf format is refused with UnsupportedFormatError" do
      referral = denied_referral

      error = assert_raises(Corvid::LetterGenerator::UnsupportedFormatError) do
        generate_letter(referral: referral, type: :denial, format: :pdf)
      end
      assert_kind_of ArgumentError, error
      assert_match(/pdf/i, error.message)
    end

    # 37
    test "unknown type, recipient or format raises ArgumentError" do
      referral = denied_referral

      [
        { type: :pend }, { type: :modification }, { recipient: :guardian }, { format: :docx }
      ].each do |bad|
        args = { type: :denial }.merge(bad)
        assert_raises(ArgumentError, bad.inspect) { generate_letter(referral: referral, **args) }
      end
    end
  end
end
