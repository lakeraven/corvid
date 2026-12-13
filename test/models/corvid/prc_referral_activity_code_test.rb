# frozen_string_literal: true

require "test_helper"
require_relative "../../support/opaque_token_samples"

module Corvid
  # Red-first spec for issue #705 on PrcReferral: the free-text
  # current_activity column is replaced by a constrained activity code plus a
  # reviewer_identifier token, and the display text is derived, never stored.
  class PrcReferralActivityCodeTest < ActiveSupport::TestCase
    S = OpaqueTokenSamples
    TENANT = "tnt_activity_code"

    NOT_ACTIVITY_CODES = [
      "Assigned to reviewer 456", "Submitted via FHIR PAS", "Assigned to reviewer",
      "ASSIGNED_TO_REVIEWER", "assigned_to_reviewer ", " submitted_via_fhir_pas", "assigned-to-reviewer",
      "synthetic_activity", ""
    ].freeze

    # Free text that no message may repeat. The near-miss codes are left out:
    # a message may name the accepted codes.
    ECHO_CHECKED_CODES = [ "Assigned to reviewer 456", "synthetic_activity" ].freeze

    NOT_PRACTITIONER_TOKENS = S::NOT_VAULT_TOKENS.transform_values { |value|
      value.sub(/\Adc/, "pr").sub(/\ADC/, "PR").sub(/\ADc/, "Pr")
    }.merge(
      "patient token" => S::PATIENT_TOKEN,
      "tenant token" => S::TENANT_TOKEN,
      "three-letter pr-prefixed token" => "pra_#{S::BODY}",
      "engine claim identifier" => S::ENGINE_CLAIM_IDENTIFIER
    ).freeze

    test "the free-text current_activity column is gone" do
      refute_includes PrcReferral.column_names, "current_activity"
    end

    test "current_activity_code and reviewer_identifier are nullable string columns" do
      %w[current_activity_code reviewer_identifier].each do |name|
        column = PrcReferral.columns_hash[name]
        refute_nil column, "expected corvid_prc_referrals.#{name}"
        assert_equal :string, column.type
        assert column.null, "#{name} should be nullable"
        assert_nil column.default
      end
    end

    test "ACTIVITY_CODES is exactly the two activities the engine writes" do
      assert_equal %w[submitted_via_fhir_pas assigned_to_reviewer], PrcReferral::ACTIVITY_CODES
      assert PrcReferral::ACTIVITY_CODES.frozen?
    end

    test "a referral with no activity code is valid and displays nothing" do
      with_tenant(TENANT) do
        referral = create_prc_referral!
        assert_nil referral.current_activity_code
        assert_nil referral.reviewer_identifier
        assert_nil referral.current_activity
      end
    end

    test "submitted_via_fhir_pas is stored without a reviewer and displays its text" do
      with_tenant(TENANT) do
        referral = create_prc_referral!
        referral.update!(current_activity_code: "submitted_via_fhir_pas")

        referral.reload
        assert_equal "submitted_via_fhir_pas", referral.current_activity_code
        assert_nil referral.reviewer_identifier
        assert_equal "Submitted via FHIR PAS", referral.current_activity
      end
    end

    test "assigned_to_reviewer is stored with a practitioner token and displays text with no token" do
      with_tenant(TENANT) do
        referral = create_prc_referral!
        referral.update!(current_activity_code: "assigned_to_reviewer", reviewer_identifier: S::PRACTITIONER_TOKEN)

        referral.reload
        assert_equal "assigned_to_reviewer", referral.current_activity_code
        assert_equal S::PRACTITIONER_TOKEN, referral.reviewer_identifier
        assert_equal "Assigned to reviewer", referral.current_activity
        refute_includes referral.current_activity, S::PRACTITIONER_TOKEN
        refute_match(/[0-9A-HJKMNP-TV-Z]{26}/, referral.current_activity)
      end
    end

    NOT_ACTIVITY_CODES.each do |value|
      test "current_activity_code refuses #{value.inspect} and stores nothing" do
        with_tenant(TENANT) do
          referral = create_prc_referral!

          refute referral.update(current_activity_code: value)
          assert referral.errors[:current_activity_code].any?, "expected an error on current_activity_code"
          assert_no_echo referral, value if ECHO_CHECKED_CODES.include?(value)
          assert_nil referral.reload.current_activity_code
        end
      end
    end

    test "an unknown activity code is refused even with a valid reviewer" do
      with_tenant(TENANT) do
        referral = create_prc_referral!

        refute referral.update(current_activity_code: "Assigned to reviewer 456", reviewer_identifier: S::PRACTITIONER_TOKEN)
        assert referral.errors[:current_activity_code].any?
        referral.reload
        assert_nil referral.current_activity_code
        assert_nil referral.reviewer_identifier
      end
    end

    test "assigned_to_reviewer without a reviewer is refused" do
      with_tenant(TENANT) do
        referral = create_prc_referral!

        refute referral.update(current_activity_code: "assigned_to_reviewer")
        assert referral.errors[:reviewer_identifier].any?
        assert_nil referral.reload.current_activity_code
      end
    end

    NOT_PRACTITIONER_TOKENS.each do |label, value|
      test "assigned_to_reviewer refuses a reviewer that is #{label} and stores nothing" do
        with_tenant(TENANT) do
          referral = create_prc_referral!

          refute referral.update(current_activity_code: "assigned_to_reviewer", reviewer_identifier: value)
          assert referral.errors[:reviewer_identifier].any?, "expected an error on reviewer_identifier"
          assert_no_echo referral, value
          referral.reload
          assert_nil referral.current_activity_code
          assert_nil referral.reviewer_identifier
        end
      end
    end

    test "a reviewer identifier is refused unless the code is assigned_to_reviewer" do
      with_tenant(TENANT) do
        [ nil, "submitted_via_fhir_pas" ].each do |code|
          referral = create_prc_referral!

          refute referral.update(current_activity_code: code, reviewer_identifier: S::PRACTITIONER_TOKEN),
                 "expected a reviewer with code #{code.inspect} to be refused"
          assert (referral.errors[:reviewer_identifier] + referral.errors[:current_activity_code]).any?
          assert_nil referral.reload.reviewer_identifier
        end
      end
    end

    test "moving off assigned_to_reviewer requires clearing the reviewer" do
      with_tenant(TENANT) do
        referral = create_prc_referral!
        referral.update!(current_activity_code: "assigned_to_reviewer", reviewer_identifier: S::PRACTITIONER_TOKEN)

        refute referral.update(current_activity_code: nil)
        assert_equal "assigned_to_reviewer", referral.reload.current_activity_code

        referral.update!(current_activity_code: nil, reviewer_identifier: nil)
        assert_nil referral.reload.current_activity
      end
    end

    test "current_activity is read-only display text with no writer" do
      with_tenant(TENANT) do
        referral = create_prc_referral!

        assert referral.respond_to?(:current_activity)
        refute referral.respond_to?(:current_activity=)
        assert_raises(ActiveModel::UnknownAttributeError) { referral.update(current_activity: "x") }
        assert_raises(ActiveModel::UnknownAttributeError) do
          referral.update(current_activity: "Assigned to reviewer 456")
        end
        assert_raises(ActiveModel::UnknownAttributeError) do
          PrcReferral.new(current_activity: "Submitted via FHIR PAS")
        end
        refute referral.has_attribute?(:current_activity)
      end
    end

    private

    def create_prc_referral!
      kase = Case.create!(patient_identifier: "pt_act_#{SecureRandom.hex(3)}", facility_identifier: "fac_act")
      PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_act_#{SecureRandom.hex(4)}",
        facility_identifier: "fac_act"
      )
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
