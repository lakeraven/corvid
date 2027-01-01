# frozen_string_literal: true

require "corvid/adapters/base"
require_relative "adapter_contract_tests"

# Per-port contract for Corvid::Adapters::Base implementations (the EHR,
# vault, clearinghouse, payments and budget ports in
# Corvid::Adapters::Ports). Include it alongside AdapterContractTests: it
# reuses that suite's hooks (contract_adapter after contract_seed!,
# contract_unsupported, contract_fail_closed_stubs) and adds one optional
# hook, contract_unclaimed_port_defaults (Hash of operation => non-empty
# reason, default {}), for operations of a port the adapter does NOT claim
# that it still answers with a degraded default, and a second,
# contract_claimed_port_inherited_defaults (Hash of operation => non-empty
# reason, default {}), for operations of a port the adapter DOES claim that
# it does not define itself and so inherits from the Ports module.
#
# One generated test per port (test_port_contract_<port>):
#   * a CLAIMED port is fully served: none of its operations appears in
#     contract_unsupported, contract_fail_closed_stubs or
#     contract_unclaimed_port_defaults, and the adapter defines every one
#     of them itself. An operation it leaves to the Ports module's default
#     (which answers "none" without asking any backend) must be listed in
#     contract_claimed_port_inherited_defaults; an entry there for an
#     operation the adapter now defines, or for a port it does not claim,
#     is stale and fails;
#   * every operation of an UNCLAIMED port is documented in exactly one of
#     those three hooks, and each one listed in contract_unsupported raises
#     NotImplementedError (any subclass) with the seeded arguments. No
#     operation of an unclaimed port may return data undocumented: an
#     absent backend must never look like an answer.
module PortContractTests
  # Listed here, not read from Ports::ALL, so the per-port tests exist even
  # if a port goes missing. test_port_contract_covers_every_port keeps the
  # two in step.
  PORT_NAMES = %i[ehr vault clearinghouse payments budget claims_intake].freeze

  DOCUMENTING_HOOKS = %i[
    contract_unsupported
    contract_fail_closed_stubs
    contract_unclaimed_port_defaults
  ].freeze

  def self.included(base)
    base.class_eval do
      include PortContractTests::Assertions

      define_method(:test_port_contract_covers_every_port) do
        assert_equal PortContractTests::PORT_NAMES.sort, Corvid::Adapters::Ports::ALL.keys.sort,
                     "PortContractTests::PORT_NAMES must name exactly the ports in Corvid::Adapters::Ports::ALL"
      end

      define_method(:test_port_contract_claimed_ports_are_known) do
        contract_seed!
        claimed = contract_adapter.class.claimed_ports
        unknown = claimed - Corvid::Adapters::Ports::ALL.keys
        assert_empty unknown,
                     "#{contract_adapter.class} claims port(s) that are not in Ports::ALL: #{unknown.inspect}"
      end

      PortContractTests::PORT_NAMES.each do |port|
        define_method(:"test_port_contract_#{port}") do
          assert_port_contract(port)
        end
      end
    end
  end

  module Assertions
    def contract_unclaimed_port_defaults
      {}
    end

    def validate_contract_unclaimed_port_defaults!
      operations = Corvid::Adapters::Base.port_operations
      defaults = contract_unclaimed_port_defaults
      assert defaults.is_a?(Hash), "contract_unclaimed_port_defaults must be a Hash"

      defaults.each do |operation, reason|
        assert operations.include?(operation),
               "contract_unclaimed_port_defaults key #{operation.inspect} is not a port operation"
        assert reason.is_a?(String) && !reason.strip.empty?,
               "contract_unclaimed_port_defaults[#{operation.inspect}] must be a non-empty String reason"
      end
    end

    def contract_claimed_port_inherited_defaults
      {}
    end

    # Each entry must name an operation of a port the adapter claims, and
    # that operation must really be inherited from a Ports module. An entry
    # for an operation the adapter defines itself is stale.
    def validate_contract_claimed_port_inherited_defaults!(adapter_class)
      ports = Corvid::Adapters::Ports::ALL
      inherited = contract_claimed_port_inherited_defaults
      assert inherited.is_a?(Hash), "contract_claimed_port_inherited_defaults must be a Hash"

      claimed_operations = (adapter_class.claimed_ports & ports.keys).flat_map { |name| ports.fetch(name)::OPERATIONS }
      inherited.each do |operation, reason|
        assert claimed_operations.include?(operation),
               "contract_claimed_port_inherited_defaults key #{operation.inspect} is not an operation of a port " \
               "#{adapter_class} claims (#{adapter_class.claimed_ports.inspect})"
        assert reason.is_a?(String) && !reason.strip.empty?,
               "contract_claimed_port_inherited_defaults[#{operation.inspect}] must be a non-empty String reason"
        owner = adapter_class.instance_method(operation).owner
        assert ports.values.include?(owner),
               "contract_claimed_port_inherited_defaults lists #{operation.inspect}, but #{adapter_class} no " \
               "longer inherits it from a Ports module (it is defined by #{owner}); remove the stale entry"
      end
    end

    def assert_port_contract(port)
      validate_contract_hooks!
      validate_contract_unclaimed_port_defaults!
      seed = contract_seed!
      validate_required_seed_keys!(seed)

      ports = Corvid::Adapters::Ports::ALL
      adapter_class = contract_adapter.class
      claimed = adapter_class.claimed_ports
      unknown = claimed - ports.keys
      assert_empty unknown, "#{adapter_class} claims port(s) that are not in Ports::ALL: #{unknown.inspect}"
      validate_contract_claimed_port_inherited_defaults!(adapter_class)

      operations = ports.fetch(port)::OPERATIONS
      if claimed.include?(port)
        assert_claimed_port_fully_served(port, operations, adapter_class)
      else
        assert_unclaimed_port_documented(port, operations, adapter_class, seed)
      end
    end

    def assert_claimed_port_fully_served(port, operations, adapter_class)
      PortContractTests::DOCUMENTING_HOOKS.each do |hook|
        listed = operations & public_send(hook).keys
        assert_empty listed,
                     "#{adapter_class} claims the #{port.inspect} port, so it must serve every operation " \
                     "of it, but #{hook} lists #{listed.inspect}"
      end

      port_modules = Corvid::Adapters::Ports::ALL.values
      documented = contract_claimed_port_inherited_defaults.keys
      inherited = operations.select { |operation| port_modules.include?(adapter_class.instance_method(operation).owner) }
      undocumented = inherited - documented
      assert_empty undocumented,
                   "#{adapter_class} claims the #{port.inspect} port but the port is not fully served: it does " \
                   "not define #{undocumented.inspect} and inherits the Ports module default, which answers " \
                   "without asking any backend. Define the operation(s) on the adapter, or list each in " \
                   "contract_claimed_port_inherited_defaults with a reason"
    end

    def assert_unclaimed_port_documented(port, operations, adapter_class, seed)
      operations.each do |operation|
        hooks = PortContractTests::DOCUMENTING_HOOKS.select { |hook| public_send(hook).key?(operation) }
        assert_equal 1, hooks.size,
                     "#{adapter_class} does not claim the #{port.inspect} port, so #{operation.inspect} must be " \
                     "documented in exactly one of #{PortContractTests::DOCUMENTING_HOOKS.join(', ')}; " \
                     "found it in #{hooks.inspect}"

        case hooks.first
        when :contract_unsupported
          assert_unclaimed_operation_raises(port, operation, seed)
        when :contract_unclaimed_port_defaults
          assert_unclaimed_operation_answers(port, operation, seed)
        end
      end
    end

    def assert_unclaimed_operation_raises(port, operation, seed)
      args, kwargs = contract_call_args(operation, seed)
      assert_raises(
        NotImplementedError,
        "#{operation.inspect} is listed in contract_unsupported for the unclaimed #{port.inspect} port, " \
        "so it must raise NotImplementedError (or a subclass) instead of returning data"
      ) do
        contract_adapter.public_send(operation, *args, **kwargs)
      end
    end

    # An operation documented as a degraded default answers; one that
    # raises belongs in contract_unsupported. The answer must be a degraded
    # default (nil, an empty Hash or an empty Array): an unclaimed port has
    # no backend, so anything else is data nobody supplied.
    def assert_unclaimed_operation_answers(port, operation, seed)
      args, kwargs = contract_call_args(operation, seed)
      begin
        result = contract_adapter.public_send(operation, *args, **kwargs)
      rescue NotImplementedError => error
        flunk("#{operation.inspect} is listed in contract_unclaimed_port_defaults for the unclaimed " \
              "#{port.inspect} port but raised #{error.class}; list it in contract_unsupported instead")
      end

      degraded = result.nil? || ((result.is_a?(Hash) || result.is_a?(Array)) && result.empty?)
      assert degraded,
             "#{operation.inspect} is listed in contract_unclaimed_port_defaults for the unclaimed " \
             "#{port.inspect} port, and an unclaimed port must not answer with data: expected nil, an empty " \
             "Hash or an empty Array, got #{result.inspect}"
    end
  end
end
