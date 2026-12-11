# frozen_string_literal: true

require "test_helper"

# corvid#118 amendment 4: determinations cannot attach via save(validate: false).
class Corvid::DeterminationDeterminableBypassTest < ActiveSupport::TestCase
  TENANT = "tnt_118"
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

  test "save(validate: false) does not persist a determination on a social care referral" do
    with_tenant(TENANT) do
      social = Corvid::SocialCareReferral.create!(
        facility_identifier: FACILITY, patient_identifier: "pt_118_det_bypass"
      )
      det = Corvid::Determination.new(
        determinable: social, decision_method: "automated", outcome: "approved"
      )

      assert_refused { det.save(validate: false) }

      assert_equal 0,
                   Corvid::Determination.unscoped.where(
                     determinable_type: "Corvid::SocialCareReferral"
                   ).count
    end
  end
end
