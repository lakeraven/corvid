# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "corvid/adapters/base"

# The adapter contract split into ports: one module per concern, so a
# tenant can pair an EHR adapter with a separate clearinghouse or payments
# adapter instead of one class implementing everything.
class Corvid::Adapters::PortsTest < Minitest::Test
  EXPECTED_OPERATIONS = {
    ehr: %i[
      find_patient search_patients find_practitioner search_practitioners
      find_referral create_referral update_referral list_referrals
      get_site_params get_care_team get_conditions get_medications
      get_coverages list_claims verify_eligibility verify_tribal_enrollment
      verify_identity_documents verify_residency
    ],
    vault: %i[store_text fetch_text dereference dereference_many resolve_patient store_blob],
    claims_intake: %i[fetch_inbound_claims send_acknowledgment send_remittance],
    clearinghouse: %i[
      submit_claim check_claim_status fetch_remittances
      check_eligibility_detailed search_payers
    ],
    payments: %i[process_payment refund_payment],
    budget: %i[
      get_budget_summary create_obligation get_obligation_summary
      get_outstanding_obligations get_obligations release_obligation
      get_obligation get_obligation_by_referral record_payment get_payments
      update_obligation_status
    ]
  }.freeze

  EXPECTED_MODULE_NAMES = {
    ehr: :Ehr,
    vault: :Vault,
    clearinghouse: :Clearinghouse,
    payments: :Payments,
    budget: :Budget,
    claims_intake: :ClaimsIntake
  }.freeze

  EXPECTED_OPERATION_COUNT = 45

  # One operation per port whose Ports default raises, with the arguments
  # to call it with.
  RAISING_DEFAULTS = {
    ehr: [ :find_patient, [ "pt_probe" ] ],
    vault: [ :resolve_patient, [ { "name" => "TEST PATIENT PROBE" } ] ],
    clearinghouse: [ :search_payers, [ "probe" ] ],
    payments: [ :refund_payment, [ "pay_probe" ] ],
    budget: [ :release_obligation, [ "ob_probe" ] ],
    claims_intake: [ :fetch_inbound_claims, [], { since: nil } ]
  }.freeze

  LIB_DIR = File.expand_path("../../../lib", __dir__)

  def test_expected_operations_table_has_forty_five_distinct_operations
    all = EXPECTED_OPERATIONS.values.flatten
    assert_equal EXPECTED_OPERATION_COUNT, all.size
    assert_equal all.size, all.uniq.size
  end

  EXPECTED_OPERATIONS.each do |port, operations|
    define_method(:"test_#{port}_port_is_a_module_named_by_its_symbol") do
      mod = port_module(port)
      assert_instance_of Module, mod
      assert_equal port, mod.port_name
    end

    define_method(:"test_#{port}_port_lists_its_operations") do
      listed = port_module(port)::OPERATIONS
      assert_instance_of Array, listed
      assert_predicate listed, :frozen?, "Ports::#{EXPECTED_MODULE_NAMES.fetch(port)}::OPERATIONS must be frozen"
      assert listed.all?(Symbol), "OPERATIONS must hold Symbols only, got #{listed.inspect}"
      assert_equal operations.size, listed.size
      assert_equal operations.sort, listed.sort
    end

    define_method(:"test_#{port}_port_defines_exactly_its_operations") do
      mod = port_module(port)
      assert_equal mod::OPERATIONS.sort, mod.public_instance_methods(false).sort,
                   "Ports::#{EXPECTED_MODULE_NAMES.fetch(port)} must define, as public instance methods, " \
                   "exactly its OPERATIONS"
    end
  end

  # A port file must be usable on its own: required alone in a fresh
  # process, its raising defaults raise UnsupportedOperation, not a
  # NameError for a constant the file forgot to load.
  RAISING_DEFAULTS.each do |port, (operation, arguments)|
    define_method(:"test_#{port}_port_file_required_alone_raises_unsupported_operation") do
      script = <<~RUBY
        require "corvid/adapters/ports/#{port}"
        adapter = Class.new { include Corvid::Adapters::Ports::#{EXPECTED_MODULE_NAMES.fetch(port)} }.new
        begin
          adapter.public_send(#{operation.inspect}, *#{arguments.inspect})
          print "no error"
        rescue Exception => error
          print error.class.name
        end
      RUBY

      stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I", LIB_DIR, "-e", script)

      assert_predicate status, :success?, "fresh process for the #{port} port failed: #{stderr}"
      assert_equal "Corvid::Adapters::UnsupportedOperation", stdout,
                   "corvid/adapters/ports/#{port} required on its own: #{operation} must raise " \
                   "Corvid::Adapters::UnsupportedOperation (stderr: #{stderr})"
    end
  end

  def test_claims_intake_send_acknowledgment_on_bare_class_raises_unsupported_operation
    probe = Class.new { include Corvid::Adapters::Ports::ClaimsIntake }.new

    error = assert_raises(Corvid::Adapters::UnsupportedOperation) do
      probe.send_acknowledgment(Object.new, :accepted)
    end

    assert_equal :claims_intake, error.port
    assert_equal :send_acknowledgment, error.operation
  end

  def test_all_maps_each_port_symbol_to_its_module
    all = Corvid::Adapters::Ports::ALL
    assert_instance_of Hash, all
    assert_predicate all, :frozen?, "Ports::ALL must be frozen"
    assert_equal %i[budget claims_intake clearinghouse ehr payments vault], all.keys.sort
    EXPECTED_MODULE_NAMES.each do |port, constant|
      assert_same Corvid::Adapters::Ports.const_get(constant), all.fetch(port)
    end
  end

  def test_operations_is_the_sorted_list_of_all_forty_five
    operations = Corvid::Adapters::Ports.operations
    assert_instance_of Array, operations
    assert_equal EXPECTED_OPERATION_COUNT, operations.size
    assert_equal EXPECTED_OPERATIONS.values.flatten.sort, operations
  end

  def test_port_for_names_the_port_of_an_operation
    assert_equal :clearinghouse, Corvid::Adapters::Ports.port_for(:submit_claim)
    EXPECTED_OPERATIONS.each do |port, operations|
      operations.each do |operation|
        assert_equal port, Corvid::Adapters::Ports.port_for(operation),
                     "Ports.port_for(#{operation.inspect})"
      end
    end
  end

  def test_port_for_an_unknown_operation_is_nil
    assert_nil Corvid::Adapters::Ports.port_for(:no_such_op)
  end

  def test_port_operations_are_pairwise_disjoint
    modules = Corvid::Adapters::Ports::ALL
    modules.keys.combination(2).each do |left, right|
      shared = modules.fetch(left)::OPERATIONS & modules.fetch(right)::OPERATIONS
      assert_empty shared, "ports #{left.inspect} and #{right.inspect} both list #{shared.inspect}"
    end
  end

  def test_ports_together_are_exactly_the_base_public_contract
    listed = Corvid::Adapters::Ports::ALL.values.flat_map { |mod| mod::OPERATIONS }
    assert_equal EXPECTED_OPERATION_COUNT, listed.size
    assert_equal listed.size, listed.uniq.size, "an operation is listed by more than one port"

    base_api = Corvid::Adapters::Base.public_instance_methods - Object.public_instance_methods
    assert_empty base_api - listed, "Base public methods left outside every port"
    assert_empty listed - base_api, "port operations that are not Base public methods"
    assert_equal base_api.sort, listed.sort
  end

  def test_a_class_including_only_the_ehr_port_has_no_other_ports_operations
    ehr_only = Class.new { include Corvid::Adapters::Ports::Ehr }.new

    assert_respond_to ehr_only, :find_patient
    %i[submit_claim process_payment store_text get_budget_summary].each do |operation|
      refute_respond_to ehr_only, operation,
                        "a class that includes only Ports::Ehr must not respond to #{operation}"
    end
  end

  private

  def port_module(port)
    Corvid::Adapters::Ports.const_get(EXPECTED_MODULE_NAMES.fetch(port))
  end
end
