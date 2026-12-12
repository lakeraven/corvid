# frozen_string_literal: true

require "test_helper"

# corvid#118 amendment 6: determinations must not attach by type/id without a
# loadable Corvid::Determinable record in the same tenant.
class Corvid::DeterminationTypeGuardTest < ActiveSupport::TestCase
  TENANT = "tnt_118"
  OTHER_TENANT = "tnt_118_other"
  FACILITY = "fac_118"

  def assert_refused
    result = nil
    raised = false
    begin
      result = yield
    rescue ActiveRecord::ActiveRecordError
      raised = true
    end
    assert raised || result == false,
           "expected refusal (false or ActiveRecord::ActiveRecordError), got #{result.inspect}"
  end

  def social_care_determination_attrs(determinable_id:)
    {
      determinable_type: "Corvid::SocialCareReferral",
      determinable_id: determinable_id,
      decision_method: "automated",
      outcome: "approved"
    }
  end

  def assert_no_social_care_determinations
    assert_equal 0,
                 Corvid::Determination.unscoped.where(
                   determinable_type: "Corvid::SocialCareReferral"
                 ).count
  end

  test "save(validate: false) refuses social care referral type with a missing determinable id" do
    with_tenant(TENANT) do
      missing_id = Corvid::SocialCareReferral.unscoped.maximum(:id).to_i + 1000
      det = Corvid::Determination.new(social_care_determination_attrs(determinable_id: missing_id))

      assert_refused { det.save(validate: false) }
      assert_no_social_care_determinations
    end
  end

  test "save(validate: false) refuses social care referral id from another tenant" do
    other_id = nil
    with_tenant(OTHER_TENANT) do
      other_id = Corvid::SocialCareReferral.create!(
        facility_identifier: FACILITY, patient_identifier: "pt_118_r3_other_tenant"
      ).id
    end

    with_tenant(TENANT) do
      det = Corvid::Determination.new(social_care_determination_attrs(determinable_id: other_id))

      assert_refused { det.save(validate: false) }
      assert_no_social_care_determinations
    end
  end

  test "a normal determination on a Case still saves" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_118_r3_case", facility_identifier: FACILITY)
      det = Corvid::Determination.new(
        determinable: kase, decision_method: "automated", outcome: "approved"
      )

      assert det.save, det.errors.full_messages.inspect
    end
  end
end
