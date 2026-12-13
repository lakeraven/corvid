# frozen_string_literal: true

require "minitest/autorun"
require "ostruct"
require "active_support/all"
require "corvid/adapters/base"
require "corvid/adapters/mock_adapter"
require "corvid/adapters/enrollment_demo_adapter"
require "corvid/adapters/fhir_adapter"
require "corvid/adapters/fhir_demo_adapter"

# Which ports an adapter class says it serves. A later slice resolves each
# port per tenant from this claim; here it is only declared.
class Corvid::Adapters::ClaimedPortsTest < Minitest::Test
  ALL_PORTS = %i[budget clearinghouse ehr payments vault].freeze

  def test_base_claims_no_ports
    assert_equal [], Corvid::Adapters::Base.claimed_ports
  end

  def test_mock_adapter_claims_every_port
    assert_equal ALL_PORTS, Corvid::Adapters::MockAdapter.claimed_ports
  end

  def test_enrollment_demo_adapter_claims_every_port
    assert_equal ALL_PORTS, Corvid::Adapters::EnrollmentDemoAdapter.claimed_ports
  end

  def test_fhir_adapter_claims_only_the_ehr_port
    assert_equal %i[ehr], Corvid::Adapters::FhirAdapter.claimed_ports
  end

  def test_fhir_demo_adapter_claims_only_the_ehr_port
    assert_equal %i[ehr], Corvid::Adapters::FhirDemoAdapter.claimed_ports
  end

  def test_claimed_ports_is_frozen
    [
      Corvid::Adapters::Base,
      Corvid::Adapters::MockAdapter,
      Corvid::Adapters::EnrollmentDemoAdapter,
      Corvid::Adapters::FhirAdapter,
      Corvid::Adapters::FhirDemoAdapter
    ].each do |adapter_class|
      assert_predicate adapter_class.claimed_ports, :frozen?, "#{adapter_class}.claimed_ports must be frozen"
    end
  end

  def test_claims_ports_sets_a_frozen_sorted_array_of_symbols
    adapter_class = Class.new(Corvid::Adapters::Base) { claims_ports :vault, :ehr, :clearinghouse }

    assert_equal %i[clearinghouse ehr vault], adapter_class.claimed_ports
    assert_predicate adapter_class.claimed_ports, :frozen?
  end

  def test_claims_ports_does_not_change_the_parent_claim
    Class.new(Corvid::Adapters::Base) { claims_ports :ehr }

    assert_equal [], Corvid::Adapters::Base.claimed_ports
  end

  def test_a_subclass_inherits_its_parents_claim
    parent = Class.new(Corvid::Adapters::Base) { claims_ports :ehr, :vault }
    child = Class.new(parent)

    assert_equal %i[ehr vault], child.claimed_ports
  end

  def test_a_subclass_that_declares_its_own_claim_replaces_the_inherited_one
    parent = Class.new(Corvid::Adapters::Base) { claims_ports :ehr, :vault }
    child = Class.new(parent) { claims_ports :payments }

    assert_equal %i[payments], child.claimed_ports
    assert_equal %i[ehr vault], parent.claimed_ports
  end

  def test_an_anonymous_subclass_of_base_with_no_claim_claims_nothing
    assert_equal [], Class.new(Corvid::Adapters::Base).claimed_ports
  end

  def test_claims_ports_rejects_an_unknown_port_name
    adapter_class = Class.new(Corvid::Adapters::Base)

    assert_raises(ArgumentError) { adapter_class.claims_ports(:ehr, :no_such_port) }
    assert_equal [], adapter_class.claimed_ports, "a rejected claim must not be recorded, even in part"
  end

  def test_claims_ports_rejects_nil
    assert_claim_rejected_and_not_recorded { |adapter_class| adapter_class.claims_ports(nil) }
  end

  def test_claims_ports_rejects_a_name_that_is_not_a_symbol_or_string
    assert_claim_rejected_and_not_recorded { |adapter_class| adapter_class.claims_ports(1) }
  end

  def test_claims_ports_rejects_an_empty_claim
    assert_claim_rejected_and_not_recorded { |adapter_class| adapter_class.claims_ports }
  end

  private

  # The rejected call must raise ArgumentError and leave both the class's
  # (inherited) claim and its parent's claim as they were.
  def assert_claim_rejected_and_not_recorded
    parent = Class.new(Corvid::Adapters::Base) { claims_ports :ehr, :vault }
    adapter_class = Class.new(parent)

    assert_raises(ArgumentError) { yield adapter_class }
    assert_equal %i[ehr vault], adapter_class.claimed_ports, "a rejected claim must not be recorded"
    assert_equal %i[ehr vault], parent.claimed_ports, "a rejected claim must not change the parent claim"
    assert_equal [], Corvid::Adapters::Base.claimed_ports
  end
end
