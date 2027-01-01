# frozen_string_literal: true

require "minitest/autorun"
require "corvid/adapters/base"

class Corvid::Adapters::BaseTest < Minitest::Test
  def setup
    @adapter = Corvid::Adapters::Base.new
  end

  # -- Patient ----------------------------------------------------------------

  def test_find_patient_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.find_patient("pt_test") }
  end

  def test_search_patients_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.search_patients("Doe") }
  end

  # -- Practitioner -----------------------------------------------------------

  def test_find_practitioner_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.find_practitioner("pr_test") }
  end

  def test_search_practitioners_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.search_practitioners("Smith") }
  end

  # -- Referral ---------------------------------------------------------------

  def test_find_referral_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.find_referral("rf_test") }
  end

  def test_create_referral_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.create_referral("pt_test", reason: "test") }
  end

  def test_update_referral_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.update_referral("rf_test", status: "active") }
  end

  def test_list_referrals_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.list_referrals("pt_test") }
  end

  # -- Vault: text storage and dereference ------------------------------------

  def test_store_text_raises_not_implemented
    assert_raises(NotImplementedError) do
      @adapter.store_text(case_token: "ct_test", kind: :note, text: "synthetic")
    end
  end

  def test_fetch_text_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.fetch_text("nt_test") }
  end

  def test_dereference_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.dereference("pt_test") }
  end

  def test_dereference_many_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.dereference_many([ "pt_test" ]) }
  end

  # -- Budget -----------------------------------------------------------------

  def test_get_budget_summary_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.get_budget_summary }
  end

  def test_create_obligation_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.create_obligation("rf_test", 100.00) }
  end

  # -- Site params ------------------------------------------------------------

  def test_get_site_params_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.get_site_params }
  end

  # -- Care team --------------------------------------------------------------

  def test_get_care_team_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.get_care_team("pt_test") }
  end

  # -- Eligibility ------------------------------------------------------------

  def test_verify_eligibility_raises_not_implemented
    assert_raises(NotImplementedError) { @adapter.verify_eligibility("pt_test", "medicaid") }
  end

  # -- Optional clinical reads default to undetermined (nil) on Base ----------

  def test_get_conditions_defaults_to_nil
    assert_nil @adapter.get_conditions("pt_test_001")
  end

  def test_get_medications_defaults_to_nil
    assert_nil @adapter.get_medications("pt_test_001")
  end

  def test_list_claims_defaults_to_nil_like_clinical_reads
    assert_nil @adapter.list_claims("pt_test_001"),
               "Base#list_claims must default to nil (unknown) like get_conditions/get_medications"
  end

  def test_get_coverages_defaults_to_empty
    assert_equal [], @adapter.get_coverages("pt_test")
  end

  # -- Optional reporting reads default to empty -----------------------------

  def test_get_obligation_summary_defaults_to_empty_hash
    assert_equal({}, @adapter.get_obligation_summary)
  end

  def test_get_outstanding_obligations_defaults_to_empty_array
    assert_equal [], @adapter.get_outstanding_obligations
  end

  def test_get_obligations_defaults_to_empty_array
    assert_equal [], @adapter.get_obligations
  end

  def test_get_obligation_defaults_to_nil
    assert_nil @adapter.get_obligation("obl_test_001")
  end

  def test_get_obligation_by_referral_defaults_to_nil
    assert_nil @adapter.get_obligation_by_referral("rf_test_001")
  end

  def test_get_payments_defaults_to_empty_array
    assert_equal [], @adapter.get_payments(obligation_id: "obl_test_001")
  end

  # -- Ports ------------------------------------------------------------------

  def test_base_includes_every_port_module
    ancestors = Corvid::Adapters::Base.ancestors
    %i[Ehr Vault Clearinghouse Payments Budget ClaimsIntake].each do |name|
      assert_includes ancestors, Corvid::Adapters::Ports.const_get(name),
                      "Corvid::Adapters::Base must include Ports::#{name}"
    end
  end

  def test_port_operations_lists_all_forty_five_operations
    operations = Corvid::Adapters::Base.port_operations
    assert_equal 45, operations.size
    assert_equal operations.size, operations.uniq.size
    assert operations.all?(Symbol), "Base.port_operations must hold Symbols only"
  end

  def test_port_operations_matches_ports_operations
    assert_equal Corvid::Adapters::Ports.operations, Corvid::Adapters::Base.port_operations.sort
  end

  def test_port_operations_are_the_base_public_contract
    base_api = Corvid::Adapters::Base.public_instance_methods - Object.public_instance_methods
    assert_equal base_api.sort, Corvid::Adapters::Base.port_operations.sort
  end

  # -- Unsupported operations raise a defined error ---------------------------

  def test_unsupported_operation_is_a_not_implemented_error
    assert_operator Corvid::Adapters::UnsupportedOperation, :<, NotImplementedError,
                    "every existing rescue NotImplementedError must still catch an unsupported operation"
  end

  # operation => [ port, positional arguments, keyword arguments ]
  RAISING_DEFAULTS = {
    find_patient: [ :ehr, [ "pt_test" ], {} ],
    search_patients: [ :ehr, [ "TEST" ], {} ],
    find_practitioner: [ :ehr, [ "pr_test" ], {} ],
    search_practitioners: [ :ehr, [ "TEST" ], {} ],
    find_referral: [ :ehr, [ "rf_test" ], {} ],
    create_referral: [ :ehr, [ "pt_test", { reason: "test" } ], {} ],
    update_referral: [ :ehr, [ "rf_test", { status: "active" } ], {} ],
    list_referrals: [ :ehr, [ "pt_test" ], {} ],
    get_site_params: [ :ehr, [], {} ],
    get_care_team: [ :ehr, [ "pt_test" ], {} ],
    verify_eligibility: [ :ehr, [ "pt_test", "medicaid" ], {} ],
    verify_tribal_enrollment: [ :ehr, [ "pt_test" ], {} ],
    verify_identity_documents: [ :ehr, [ "pt_test" ], {} ],
    verify_residency: [ :ehr, [ "pt_test" ], {} ],
    store_text: [ :vault, [], { case_token: "ct_test", kind: :note, text: "synthetic" } ],
    fetch_text: [ :vault, [ "nt_test" ], {} ],
    dereference: [ :vault, [ "pt_test" ], {} ],
    dereference_many: [ :vault, [ [ "pt_test" ] ], {} ],
    get_budget_summary: [ :budget, [], {} ],
    create_obligation: [ :budget, [ "rf_test", 100.00 ], {} ],
    release_obligation: [ :budget, [ "obl_test" ], {} ],
    record_payment: [ :budget, [], { obligation_id: "obl_test", amount: 1.0 } ],
    update_obligation_status: [ :budget, [ "obl_test" ], { status: "PARTIAL" } ],
    submit_claim: [ :clearinghouse, [ { service_code: "99213", amount: 100.0 } ], {} ],
    check_claim_status: [ :clearinghouse, [ "clm_test" ], {} ],
    fetch_remittances: [ :clearinghouse, [], {} ],
    check_eligibility_detailed: [ :clearinghouse, [ "pt_test", "TEST_PAYER" ], {} ],
    search_payers: [ :clearinghouse, [ "TEST PAYER" ], {} ],
    process_payment: [
      :payments, [], { amount_cents: 100, patient_identifier: "pt_test", description: "TEST PAYMENT" }
    ],
    refund_payment: [ :payments, [ "pay_test" ], {} ],
    resolve_patient: [ :vault, [ { "name" => "TEST PATIENT PROBE" } ], {} ],
    store_blob: [ :vault, [], { kind: :source_file, bytes: "SYNTHETIC_PROBE_BYTES" } ],
    fetch_inbound_claims: [ :claims_intake, [], { since: nil } ],
    send_acknowledgment: [ :claims_intake, [ Object.new, :accepted ], {} ],
    send_remittance: [ :claims_intake, [ [] ], {} ]
  }.freeze

  def test_raising_defaults_table_covers_thirty_five_operations
    assert_equal 35, RAISING_DEFAULTS.size
  end

  RAISING_DEFAULTS.each do |operation, (port, args, kwargs)|
    define_method(:"test_#{operation}_default_raises_unsupported_operation") do
      error = assert_raises(Corvid::Adapters::UnsupportedOperation) do
        @adapter.public_send(operation, *args, **kwargs)
      end

      assert_equal port, error.port
      assert_equal operation, error.operation
      assert_equal "Corvid::Adapters::Base##{operation} not implemented", error.message
    end
  end

  class PortlessProbeAdapter < Corvid::Adapters::Base; end

  def test_unsupported_operation_message_names_the_receiving_class
    error = assert_raises(Corvid::Adapters::UnsupportedOperation) do
      PortlessProbeAdapter.new.submit_claim({ service_code: "99213" })
    end

    assert_equal "Corvid::Adapters::BaseTest::PortlessProbeAdapter#submit_claim not implemented", error.message
    assert_equal :clearinghouse, error.port
    assert_equal :submit_claim, error.operation
  end
end
