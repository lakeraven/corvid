# frozen_string_literal: true

require "minitest/autorun"
require "ostruct"
require "active_support/all"
require "corvid/adapters/mock_adapter"
require_relative "../../support/adapter_contract_tests"
require_relative "../../support/port_contract_tests"
require_relative "../../support/claims_intake_contract_docs"
require_relative "mock_adapter_contract_test"

# Probes for the per-port contract suite itself: each runs the MockAdapter
# contract seed against an adapter whose port claim and documentation
# disagree (the suite must fail) or agree (the suite must pass).
class Corvid::Adapters::PortContractSuiteTest < Minitest::Test
  CLEARINGHOUSE_OPERATIONS = %i[
    submit_claim
    check_claim_status
    fetch_remittances
    check_eligibility_detailed
    search_payers
  ].freeze

  NO_CLEARINGHOUSE_REASON = "this probe has no clearinghouse"

  def test_suite_accepts_an_adapter_that_serves_every_port_it_claims
    probe = probe_for(Corvid::Adapters::MockAdapter)

    PortContractTests::PORT_NAMES.each { |port| run_port_contract(probe, port) }
  end

  def test_suite_rejects_a_claimed_port_with_an_unsupported_operation
    # Inherits MockAdapter's claim on every port, :clearinghouse included.
    adapter_class = Class.new(Corvid::Adapters::MockAdapter) do
      def submit_claim(_claim_data)
        raise NotImplementedError, "#{self.class}#submit_claim not implemented"
      end
    end
    assert_includes adapter_class.claimed_ports, :clearinghouse
    probe = probe_for(adapter_class)
    probe.define_singleton_method(:contract_unsupported) do
      { submit_claim: Corvid::Adapters::PortContractSuiteTest::NO_CLEARINGHOUSE_REASON }
    end

    assert_port_contract_fails(probe, :clearinghouse)
  end

  def test_suite_rejects_a_claimed_port_with_a_documented_degraded_default
    probe = probe_for(Corvid::Adapters::MockAdapter)
    probe.define_singleton_method(:contract_unclaimed_port_defaults) do
      { fetch_remittances: Corvid::Adapters::PortContractSuiteTest::NO_CLEARINGHOUSE_REASON }
    end

    assert_port_contract_fails(probe, :clearinghouse)
  end

  def test_suite_rejects_an_undocumented_operation_of_an_unclaimed_port
    # search_payers still answers from MockAdapter, and no hook says so.
    documented = CLEARINGHOUSE_OPERATIONS - %i[search_payers]
    probe = probe_for(without_clearinghouse(raising: documented))
    probe.define_singleton_method(:contract_unsupported) do
      documented.index_with { Corvid::Adapters::PortContractSuiteTest::NO_CLEARINGHOUSE_REASON }
        .merge(CLAIMS_INTAKE_CONTRACT_UNSUPPORTED)
    end

    assert_port_contract_fails(probe, :clearinghouse)
  end

  def test_suite_rejects_an_unclaimed_operation_documented_unsupported_that_returns_data
    # Every operation is documented as unsupported, but search_payers
    # still returns data instead of raising.
    raising = CLEARINGHOUSE_OPERATIONS - %i[search_payers]
    probe = probe_for(without_clearinghouse(raising: raising))
    probe.define_singleton_method(:contract_unsupported) do
      Corvid::Adapters::PortContractSuiteTest::CLEARINGHOUSE_OPERATIONS.index_with do
        Corvid::Adapters::PortContractSuiteTest::NO_CLEARINGHOUSE_REASON
      end.merge(CLAIMS_INTAKE_CONTRACT_UNSUPPORTED)
    end

    assert_port_contract_fails(probe, :clearinghouse)
  end

  def test_suite_accepts_an_unclaimed_port_whose_operations_are_all_documented
    probe = probe_for(without_clearinghouse(raising: CLEARINGHOUSE_OPERATIONS))
    probe.define_singleton_method(:contract_unsupported) do
      Corvid::Adapters::PortContractSuiteTest::CLEARINGHOUSE_OPERATIONS.index_with do
        Corvid::Adapters::PortContractSuiteTest::NO_CLEARINGHOUSE_REASON
      end.merge(CLAIMS_INTAKE_CONTRACT_UNSUPPORTED)
    end

    PortContractTests::PORT_NAMES.each { |port| run_port_contract(probe, port) }
  end

  def test_suite_accepts_an_unclaimed_operation_documented_as_a_degraded_default
    raising = CLEARINGHOUSE_OPERATIONS - %i[fetch_remittances]
    probe = probe_for(without_clearinghouse(raising: raising))
    probe.define_singleton_method(:contract_unsupported) do
      raising.index_with { Corvid::Adapters::PortContractSuiteTest::NO_CLEARINGHOUSE_REASON }
        .merge(CLAIMS_INTAKE_CONTRACT_UNSUPPORTED)
    end
    probe.define_singleton_method(:contract_unclaimed_port_defaults) do
      { fetch_remittances: "this probe answers fetch_remittances with a degraded default" }
    end

    run_port_contract(probe, :clearinghouse)
  end

  def test_suite_rejects_an_unclaimed_degraded_default_that_returns_fabricated_data
    # fetch_remittances is documented as a degraded default of the unclaimed
    # :clearinghouse port, but answers with a remittance no backend supplied.
    raising = CLEARINGHOUSE_OPERATIONS - %i[fetch_remittances]
    adapter_class = Class.new(without_clearinghouse(raising: raising)) do
      def fetch_remittances(*_args, **_kwargs)
        [ { remittance_identifier: "rm_fake", total_paid: 999 } ]
      end
    end
    refute_includes adapter_class.claimed_ports, :clearinghouse
    probe = probe_for(adapter_class)
    probe.define_singleton_method(:contract_unsupported) do
      raising.index_with { Corvid::Adapters::PortContractSuiteTest::NO_CLEARINGHOUSE_REASON }
        .merge(CLAIMS_INTAKE_CONTRACT_UNSUPPORTED)
    end
    probe.define_singleton_method(:contract_unclaimed_port_defaults) do
      { fetch_remittances: "this probe answers fetch_remittances with a degraded default" }
    end

    error = assert_port_contract_fails(probe, :clearinghouse)
    assert_match(/must not answer with data/, error.message)
    assert_match(/fetch_remittances/, error.message)
    assert_match(/rm_fake/, error.message)
  end

  def test_suite_rejects_a_claimed_port_with_an_unlisted_inherited_default
    # MockAdapter claims :budget but leaves get_obligations to Ports::Budget.
    assert_equal Corvid::Adapters::Ports::Budget,
                 Corvid::Adapters::MockAdapter.instance_method(:get_obligations).owner
    probe = probe_for(Corvid::Adapters::MockAdapter)
    probe.define_singleton_method(:contract_claimed_port_inherited_defaults) { {} }

    error = assert_port_contract_fails(probe, :budget)
    assert_match(/not fully served/, error.message)
    assert_match(/get_obligations/, error.message)
  end

  def test_suite_accepts_a_claimed_port_whose_inherited_default_is_listed
    probe = probe_for(Corvid::Adapters::MockAdapter)
    probe.define_singleton_method(:contract_claimed_port_inherited_defaults) do
      { get_obligations: "this probe leaves get_obligations to the Ports::Budget default" }
    end

    run_port_contract(probe, :budget)
  end

  def test_suite_rejects_a_stale_inherited_default_entry
    # The adapter now defines get_obligations itself, so the entry is stale.
    adapter_class = Class.new(Corvid::Adapters::MockAdapter) do
      def get_obligations(*_args, **_kwargs)
        []
      end
    end
    probe = probe_for(adapter_class)
    probe.define_singleton_method(:contract_claimed_port_inherited_defaults) do
      { get_obligations: "this entry is stale" }
    end

    error = assert_port_contract_fails(probe, :budget)
    assert_match(/stale/, error.message)

    # Without the stale entry the same adapter serves the port in full.
    probe.define_singleton_method(:contract_claimed_port_inherited_defaults) { {} }
    run_port_contract(probe, :budget)
  end

  def test_suite_rejects_an_inherited_default_entry_for_an_unclaimed_port
    probe = probe_for(without_clearinghouse(raising: CLEARINGHOUSE_OPERATIONS))
    probe.define_singleton_method(:contract_unsupported) do
      Corvid::Adapters::PortContractSuiteTest::CLEARINGHOUSE_OPERATIONS.index_with do
        Corvid::Adapters::PortContractSuiteTest::NO_CLEARINGHOUSE_REASON
      end.merge(CLAIMS_INTAKE_CONTRACT_UNSUPPORTED)
    end
    probe.define_singleton_method(:contract_claimed_port_inherited_defaults) do
      {
        get_obligations: "this probe leaves get_obligations to the Ports::Budget default",
        fetch_remittances: "not an operation of a claimed port"
      }
    end

    assert_port_contract_fails(probe, :clearinghouse)
  end

  def test_suite_rejects_an_inherited_default_entry_with_a_blank_reason
    probe = probe_for(Corvid::Adapters::MockAdapter)
    probe.define_singleton_method(:contract_claimed_port_inherited_defaults) { { get_obligations: " " } }

    assert_port_contract_fails(probe, :budget)
  end

  private

  # A MockAdapter that claims every port except :clearinghouse and raises
  # NotImplementedError from the listed clearinghouse operations.
  def without_clearinghouse(raising:)
    Class.new(Corvid::Adapters::MockAdapter) do
      claims_ports :ehr, :vault, :payments, :budget

      raising.each do |operation|
        define_method(operation) do |*_args, **_kwargs|
          raise NotImplementedError, "#{self.class}##{operation} not implemented"
        end
      end
    end
  end

  def probe_for(adapter_class)
    probe = Corvid::Adapters::MockAdapterContractTest.new("probe")
    probe.instance_variable_set(:@adapter, adapter_class.new.tap(&:reset!))
    probe
  end

  def run_port_contract(probe, port)
    probe.send(:"test_port_contract_#{port}")
  end

  def assert_port_contract_fails(probe, port)
    assert_raises(Minitest::Assertion) { run_port_contract(probe, port) }
  end
end
