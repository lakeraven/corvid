# frozen_string_literal: true

require "test_helper"

# corvid#963, review round 3: an adapter without patient search (the
# default Ports::Ehr#search_patients raises UnsupportedOperation, a
# NotImplementedError and so not a StandardError) is a failed lookup. It
# answers could_not_determine / lookup_failed and is audited once.
class Corvid::CoverageConfirmationServiceRound3Test < ActiveSupport::TestCase
  TENANT = "tnt_963"
  SERVICE = "SVC963"
  SERVICE_DATE = Date.new(2026, 7, 15)
  PATIENT_NAME = "Testy Quill"
  DOB = Date.new(1980, 3, 14)

  class NotImplementedAdapter
    def search_patients(_query)
      raise NotImplementedError, "no patient search"
    end
  end

  def confirm(adapter)
    Corvid::CoverageConfirmationService.new(tenant: TENANT, adapter: adapter).confirm(
      requested_by: "usr_963_clerk", requesting_organization: "org_963_facility",
      service_code: SERVICE, service_date: SERVICE_DATE,
      patient_name: PATIENT_NAME, date_of_birth: DOB
    )
  end

  def audits = Corvid::CoverageConfirmation.unscoped.to_a

  test "an adapter inheriting the default search_patients answers lookup_failed with one audit row" do
    adapter = Class.new(Corvid::Adapters::Base).new
    assert_raises(Corvid::Adapters::UnsupportedOperation) { adapter.search_patients(PATIENT_NAME) }

    result = confirm(adapter)

    assert_equal [ :could_not_determine, :lookup_failed ], [ result.answer, result.reason ]
    assert_nil result.authorization_number
    assert_equal 1, audits.size
    audit = audits.first
    assert_equal %w[could_not_determine lookup_failed patient_and_date_of_birth],
      [ audit.answer, audit.reason, audit.lookup_method ]
    assert_nil audit.prc_referral_id
  end

  test "an adapter raising a bare NotImplementedError answers lookup_failed with one audit row" do
    result = confirm(NotImplementedAdapter.new)

    assert_equal [ :could_not_determine, :lookup_failed ], [ result.answer, result.reason ]
    assert_equal 1, audits.size
    assert_equal "lookup_failed", audits.first.reason
  end
end
