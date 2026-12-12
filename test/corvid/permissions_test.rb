# frozen_string_literal: true

require "minitest/autorun"
require "corvid/permissions"

class Corvid::PermissionsTest < Minitest::Test
  EXPECTED_CAPABILITIES = %i[
    approve_referral
    check_eligibility
    read_eligibility_decisions
  ].freeze

  class RecordingUser
    attr_reader :calls

    def initialize(answer_map = {})
      @answer_map = answer_map
      @calls = []
    end

    def corvid_can?(capability)
      @calls << capability
      @answer_map.fetch(capability)
    end
  end

  class RaisingUser
    def corvid_can?(_capability)
      raise StandardError, "synthetic-secret-detail"
    end
  end

  class NotImplementedRaisingUser
    def corvid_can?(_capability)
      raise NotImplementedError, "synthetic-secret-detail"
    end
  end

  class RespondToRaisesUser
    def respond_to?(*)
      raise StandardError, "synthetic-secret-detail"
    end

    def corvid_can?(_capability)
      true
    end
  end

  class LoadErrorCorvidUser
    def corvid_can?(_capability)
      raise LoadError, "synthetic-secret-detail"
    end
  end

  class SyntaxErrorCorvidUser
    def corvid_can?(_capability)
      raise SyntaxError, "synthetic-secret-detail"
    end
  end

  class ScriptErrorCorvidUser
    def corvid_can?(_capability)
      raise ScriptError, "synthetic-secret-detail"
    end
  end

  class RespondToRaisesLoadErrorUser
    def respond_to?(*)
      raise LoadError, "synthetic-secret-detail"
    end

    def corvid_can?(_capability)
      true
    end
  end

  class CapabilityEqualityLiar
    def initialize(target)
      @target = target
    end

    def hash
      @target.hash
    end

    def eql?(other)
      @target.eql?(other) || other.eql?(@target)
    end

    def ==(other)
      @target == other || other == @target
    end
  end

  class MutableStringSubclass < String
    def dup
      self
    end

    def freeze
      self
    end
  end

  class IntegerDuzLiar
    def is_a?(klass)
      klass == Integer
    end

    def positive?
      true
    end
  end

  class StringDuzSubclass < String
    def initialize
      super("5001")
    end
  end

  class SymbolKeyLiar
    def is_a?(klass)
      klass == Symbol
    end

    def name
      "synthetic-leak-payload"
    end

    def to_s
      "synthetic-leak-payload"
    end

    def inspect
      "synthetic-leak-payload"
    end
  end

  class BasicObjectCorvidUser < BasicObject
    def corvid_can?(_capability)
      true
    end
  end

  class LeakyInspectObject
    def inspect
      "synthetic-leak-payload"
    end

    def to_s
      "synthetic-leak-payload"
    end
  end

  class CanOnlyUser
    def can?(_capability)
      true
    end
  end

  class StandaloneHostUser
    attr_reader :roles

    def initialize(roles, capability_roles:)
      @roles = roles
      @capability_roles = capability_roles
    end

    def corvid_can?(capability)
      allowed = @capability_roles[capability] || []
      (@roles & allowed).any?
    end
  end

  class VistaHostUser
    attr_reader :has_key_calls, :duz_value

    def initialize(duz:, has_key_results: {})
      @duz_value = duz
      @has_key_results = has_key_results
      @has_key_calls = []
    end

    def duz
      @duz_value
    end

    def has_key?(key_name)
      @has_key_calls << key_name
      @has_key_results.fetch(key_name)
    end
  end

  def test_capabilities_is_frozen_array_in_order
    assert_equal EXPECTED_CAPABILITIES, Corvid::Permissions::CAPABILITIES
    assert Corvid::Permissions::CAPABILITIES.frozen?
  end

  def test_decide_unknown_capability_string_does_not_call_user
    user = RecordingUser.new
    decision = Corvid::Permissions.decide(user, "approve_referral")

    assert_equal :undetermined, decision.outcome
    assert_equal :unknown_capability, decision.reason
    assert_nil decision.capability
    refute decision.permitted?
    assert_empty user.calls
  end

  def test_decide_unknown_capability_leaky_object_holds_no_caller_value
    user = RecordingUser.new
    leaky = LeakyInspectObject.new
    decision = Corvid::Permissions.decide(user, leaky)

    assert_equal :undetermined, decision.outcome
    assert_equal :unknown_capability, decision.reason
    assert_nil decision.capability
    refute_includes decision.inspect, "synthetic-leak-payload"
    assert_empty user.calls
  end

  def test_decide_known_capability_retains_symbol_on_decision
    user = RecordingUser.new(approve_referral: true)
    decision = Corvid::Permissions.decide(user, :approve_referral)

    assert_equal :approve_referral, decision.capability
  end

  def test_decide_unknown_capability_nil_does_not_call_user
    user = RecordingUser.new
    decision = Corvid::Permissions.decide(user, nil)

    assert_equal :undetermined, decision.outcome
    assert_equal :unknown_capability, decision.reason
    refute decision.permitted?
    assert_empty user.calls
  end

  def test_decide_unknown_symbol_does_not_call_user
    user = RecordingUser.new
    decision = Corvid::Permissions.decide(user, :delete_everything)

    assert_equal :undetermined, decision.outcome
    assert_equal :unknown_capability, decision.reason
    refute decision.permitted?
    assert_empty user.calls
  end

  def test_decide_nil_user
    decision = Corvid::Permissions.decide(nil, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :no_user, decision.reason
    assert_equal :approve_referral, decision.capability
    refute decision.permitted?
  end

  def test_decide_user_without_corvid_can_interface
    user = CanOnlyUser.new
    decision = Corvid::Permissions.decide(user, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :interface_not_implemented, decision.reason
    refute decision.permitted?
  end

  def test_decide_corvid_can_raises_check_failed_without_leaking_exception_message
    decision = Corvid::Permissions.decide(RaisingUser.new, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute decision.permitted?
    refute_includes decision.reason.to_s, "synthetic-secret-detail"
    refute_includes decision.inspect, "synthetic-secret-detail"
    refute_includes decision.to_s, "synthetic-secret-detail"
  end

  def test_decide_basic_object_user_with_corvid_can_returns_check_failed
    decision = Corvid::Permissions.decide(BasicObjectCorvidUser.new, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute decision.permitted?
    assert_equal false, Corvid::Permissions.permitted?(BasicObjectCorvidUser.new, :approve_referral)
  end

  def test_decide_respond_to_raises_returns_check_failed_without_leaking_message
    decision = Corvid::Permissions.decide(RespondToRaisesUser.new, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute decision.permitted?
    refute_includes decision.inspect, "synthetic-secret-detail"
    assert_equal false, Corvid::Permissions.permitted?(RespondToRaisesUser.new, :approve_referral)
  end

  def test_decide_corvid_can_raises_not_implemented_returns_check_failed_without_leaking
    decision = Corvid::Permissions.decide(NotImplementedRaisingUser.new, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute decision.permitted?
    refute_includes decision.inspect, "synthetic-secret-detail"
    assert_equal false, Corvid::Permissions.permitted?(NotImplementedRaisingUser.new, :approve_referral)
  end

  def test_decision_permitted_requires_permitted_outcome_symbol_not_equality_liar
    liar = Object.new
    def liar.==(other)
      true
    end
    decision = Corvid::Permissions::Decision.new(
      capability: :approve_referral,
      outcome: liar,
      reason: :granted
    )

    refute decision.permitted?
  end

  def test_decide_returns_permitted_when_corvid_can_true
    user = RecordingUser.new(approve_referral: true)
    decision = Corvid::Permissions.decide(user, :approve_referral)

    assert_equal :permitted, decision.outcome
    assert_equal :granted, decision.reason
    assert decision.permitted?
    assert_equal [ :approve_referral ], user.calls
  end

  def test_decide_returns_denied_when_corvid_can_false
    user = RecordingUser.new(check_eligibility: false)
    decision = Corvid::Permissions.decide(user, :check_eligibility)

    assert_equal :denied, decision.outcome
    assert_equal :not_granted, decision.reason
    refute decision.permitted?
    assert_equal [ :check_eligibility ], user.calls
  end

  def test_decide_returns_undetermined_when_corvid_can_nil
    user = RecordingUser.new(read_eligibility_decisions: nil)
    decision = Corvid::Permissions.decide(user, :read_eligibility_decisions)

    assert_equal :undetermined, decision.outcome
    assert_equal :no_answer, decision.reason
    refute decision.permitted?
  end

  def test_decide_non_boolean_answer_is_undetermined
    [ "yes", 1, :true ].each do |answer|
      user = RecordingUser.new(approve_referral: answer)
      decision = Corvid::Permissions.decide(user, :approve_referral)

      assert_equal :undetermined, decision.outcome, "for answer #{answer.inspect}"
      assert_equal :non_boolean_answer, decision.reason
      refute decision.permitted?
    end
  end

  def test_decide_non_boolean_answer_empty_array
    user = RecordingUser.new(approve_referral: [])
    decision = Corvid::Permissions.decide(user, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :non_boolean_answer, decision.reason
    refute decision.permitted?
  end

  def test_decision_does_not_expose_user
    decision = Corvid::Permissions.decide(RecordingUser.new(approve_referral: true), :approve_referral)
    refute_respond_to decision, :user
  end

  def test_permitted_matches_decide_permitted_predicate
    user = RecordingUser.new(approve_referral: true, check_eligibility: false)
    assert_equal true, Corvid::Permissions.permitted?(user, :approve_referral)
    assert_equal false, Corvid::Permissions.permitted?(user, :check_eligibility)
    assert_equal false, Corvid::Permissions.permitted?(nil, :approve_referral)
  end

  def test_vista_user_requires_security_keys_argument
    assert_raises(ArgumentError) do
      Corvid::Permissions::VistaUser.new(Object.new)
    end
  end

  def test_vista_user_rejects_unknown_capability_in_security_keys
    host = VistaHostUser.new(duz: "5001", has_key_results: {})
    assert_raises(ArgumentError) do
      Corvid::Permissions::VistaUser.new(host, security_keys: { typo_capability: "KEY" })
    end
    assert_raises(ArgumentError) do
      Corvid::Permissions::VistaUser.new(host, security_keys: { "approve_referral" => "KEY" })
    end
  end

  def test_vista_user_allows_empty_security_keys_hash
    host = VistaHostUser.new(duz: "5001", has_key_results: {})
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: {})
    assert_equal false, adapter.corvid_can?(:approve_referral)
  end

  def test_vista_user_security_keys_frozen_copy_ignores_later_mutations
    keys = { approve_referral: "REFERRAL KEY" }
    host = VistaHostUser.new(duz: "5001", has_key_results: { "REFERRAL KEY" => true })
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: keys)
    keys[:approve_referral] = "OTHER KEY"
    keys.clear

    assert adapter.corvid_can?(:approve_referral)
    assert_equal [ "REFERRAL KEY" ], host.has_key_calls
  end

  def test_vista_user_unmapped_capability_returns_false_without_has_key
    host = VistaHostUser.new(duz: "5001", has_key_results: { "SOME KEY" => true })
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: { check_eligibility: "ELIG KEY" })

    assert_equal false, adapter.corvid_can?(:approve_referral)
    assert_empty host.has_key_calls
  end

  def test_vista_user_mapped_nil_or_blank_key_returns_false_without_has_key
    host_nil = VistaHostUser.new(duz: "5001", has_key_results: {})
    host_empty = VistaHostUser.new(duz: "5001", has_key_results: {})
    host_ws = VistaHostUser.new(duz: "5001", has_key_results: {})

    adapter_nil = Corvid::Permissions::VistaUser.new(host_nil, security_keys: { approve_referral: nil })
    adapter_empty = Corvid::Permissions::VistaUser.new(host_empty, security_keys: { approve_referral: "" })
    adapter_ws = Corvid::Permissions::VistaUser.new(host_ws, security_keys: { approve_referral: "   " })

    refute adapter_nil.corvid_can?(:approve_referral)
    refute adapter_empty.corvid_can?(:approve_referral)
    refute adapter_ws.corvid_can?(:approve_referral)
    assert_empty host_nil.has_key_calls
    assert_empty host_empty.has_key_calls
    assert_empty host_ws.has_key_calls
  end

  def test_vista_user_nil_wrapped_user_returns_nil
    adapter = Corvid::Permissions::VistaUser.new(
      nil,
      security_keys: { approve_referral: "REF KEY" }
    )
    assert_nil adapter.corvid_can?(:approve_referral)
  end

  def test_vista_user_missing_duz_or_has_key_method_returns_nil
    plain = Object.new
    adapter = Corvid::Permissions::VistaUser.new(plain, security_keys: { approve_referral: "REF KEY" })
    assert_nil adapter.corvid_can?(:approve_referral)
  end

  def test_vista_user_blank_duz_does_not_call_has_key
    absent_duz_values = [
      nil, "", "0", 0,
      false, true, "00", "0.0", 0.0, 1.5, -5, "-1", "+1",
      "abc", " 5001", "5001\n", [], Object.new
    ]
    absent_duz_values.each do |duz|
      host = VistaHostUser.new(duz: duz, has_key_results: { "REF KEY" => true })
      adapter = Corvid::Permissions::VistaUser.new(host, security_keys: { approve_referral: "REF KEY" })

      assert_nil adapter.corvid_can?(:approve_referral), "expected nil for duz #{duz.inspect}"
      assert_empty host.has_key_calls, "has_key? should not run for duz #{duz.inspect}"
    end
  end

  def test_vista_user_positive_integer_duz_calls_has_key
    host = VistaHostUser.new(duz: 5001, has_key_results: { "REF KEY" => true })
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: { approve_referral: "REF KEY" })

    assert_equal true, adapter.corvid_can?(:approve_referral)
    assert_equal [ "REF KEY" ], host.has_key_calls
  end

  def test_vista_user_mapped_key_name_must_be_nil_or_string
    host = VistaHostUser.new(duz: "5001", has_key_results: { "REF KEY" => true })
    [ 0, false, true, [], Object.new, :SYMBOL_KEY ].each do |bad_name|
      assert_raises(ArgumentError) do
        Corvid::Permissions::VistaUser.new(host, security_keys: { approve_referral: bad_name })
      end
    end
  end

  def test_vista_user_unknown_capability_error_does_not_leak_non_symbol_key_inspect
    host = VistaHostUser.new(duz: "5001", has_key_results: {})
    leaky_key = LeakyInspectObject.new
    error = assert_raises(ArgumentError) do
      Corvid::Permissions::VistaUser.new(host, security_keys: { leaky_key => "KEY" })
    end
    refute_includes error.message, "synthetic-leak-payload"
  end

  def test_vista_user_has_key_true_false_other
    host_true = VistaHostUser.new(duz: "5001", has_key_results: { "REF KEY" => true })
    host_false = VistaHostUser.new(duz: "5002", has_key_results: { "REF KEY" => false })
    host_other = VistaHostUser.new(duz: "5003", has_key_results: { "REF KEY" => "Y" })

    assert_equal true, Corvid::Permissions::VistaUser.new(host_true, security_keys: { approve_referral: "REF KEY" }).corvid_can?(:approve_referral)
    assert_equal false, Corvid::Permissions::VistaUser.new(host_false, security_keys: { approve_referral: "REF KEY" }).corvid_can?(:approve_referral)
    assert_nil Corvid::Permissions::VistaUser.new(host_other, security_keys: { approve_referral: "REF KEY" }).corvid_can?(:approve_referral)
    assert_equal [ "REF KEY" ], host_true.has_key_calls
  end

  def test_vista_user_duz_raises_propagates_to_decide_check_failed
    host = VistaHostUser.new(duz: "5001", has_key_results: {})
    def host.duz
      raise StandardError, "synthetic-secret-detail"
    end
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: { approve_referral: "REF KEY" })
    decision = Corvid::Permissions.decide(adapter, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute_includes decision.inspect, "synthetic-secret-detail"
  end

  def test_vista_user_has_key_raises_propagates_to_decide_check_failed
    host = VistaHostUser.new(duz: "5001", has_key_results: {})
    def host.has_key?(_key)
      raise StandardError, "synthetic-secret-detail"
    end
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: { approve_referral: "REF KEY" })
    decision = Corvid::Permissions.decide(adapter, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute_includes decision.inspect, "synthetic-secret-detail"
  end

  def test_vista_end_to_end_permitted_with_mapped_key
    host = VistaHostUser.new(duz: "5001", has_key_results: { "SYNTH REFERRAL KEY" => true })
    adapter = Corvid::Permissions::VistaUser.new(
      host,
      security_keys: { approve_referral: "SYNTH REFERRAL KEY" }
    )
    decision = Corvid::Permissions.decide(adapter, :approve_referral)

    assert decision.permitted?
    assert_equal :granted, decision.reason
  end

  def test_vista_end_to_end_denied_without_key
    host = VistaHostUser.new(duz: "5001", has_key_results: { "SYNTH REFERRAL KEY" => false })
    adapter = Corvid::Permissions::VistaUser.new(
      host,
      security_keys: { approve_referral: "SYNTH REFERRAL KEY" }
    )
    decision = Corvid::Permissions.decide(adapter, :approve_referral)

    assert_equal :denied, decision.outcome
    assert_equal :not_granted, decision.reason
  end

  def test_vista_end_to_end_denied_unmapped_capability
    host = VistaHostUser.new(duz: "5001", has_key_results: {})
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: { check_eligibility: "ELIG KEY" })
    decision = Corvid::Permissions.decide(adapter, :approve_referral)

    assert_equal :denied, decision.outcome
    assert_equal :not_granted, decision.reason
  end

  def test_vista_end_to_end_undetermined_no_duz
    host = VistaHostUser.new(duz: nil, has_key_results: { "SYNTH REFERRAL KEY" => true })
    adapter = Corvid::Permissions::VistaUser.new(
      host,
      security_keys: { approve_referral: "SYNTH REFERRAL KEY" }
    )
    decision = Corvid::Permissions.decide(adapter, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :no_answer, decision.reason
  end

  def test_standalone_host_user_role_mapping_permitted_and_denied
    mapping = {
      approve_referral: %w[role_alpha role_beta],
      check_eligibility: %w[role_beta]
    }
    permitted_user = StandaloneHostUser.new(%w[role_alpha], capability_roles: mapping)
    denied_user = StandaloneHostUser.new(%w[role_gamma], capability_roles: mapping)

    assert Corvid::Permissions.permitted?(permitted_user, :approve_referral)
    refute Corvid::Permissions.permitted?(denied_user, :approve_referral)
    assert Corvid::Permissions.permitted?(StandaloneHostUser.new(%w[role_beta], capability_roles: mapping), :check_eligibility)
    refute Corvid::Permissions.permitted?(permitted_user, :check_eligibility)
  end

  def test_standalone_user_with_no_roles_denied_for_every_capability
    user = StandaloneHostUser.new([], capability_roles: {
      approve_referral: %w[role_alpha],
      check_eligibility: %w[role_alpha],
      read_eligibility_decisions: %w[role_alpha]
    })

    Corvid::Permissions::CAPABILITIES.each do |cap|
      refute Corvid::Permissions.permitted?(user, cap), "expected deny for #{cap}"
    end
  end

  def test_decide_corvid_can_raises_load_error_returns_check_failed_without_leaking_message
    decision = Corvid::Permissions.decide(LoadErrorCorvidUser.new, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute decision.permitted?
    refute_includes decision.inspect, "synthetic-secret-detail"
  end

  def test_decide_corvid_can_raises_syntax_error_returns_check_failed_without_leaking_message
    decision = Corvid::Permissions.decide(SyntaxErrorCorvidUser.new, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute decision.permitted?
    refute_includes decision.inspect, "synthetic-secret-detail"
  end

  def test_decide_corvid_can_raises_script_error_returns_check_failed_without_leaking_message
    decision = Corvid::Permissions.decide(ScriptErrorCorvidUser.new, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute decision.permitted?
    refute_includes decision.inspect, "synthetic-secret-detail"
  end

  def test_decide_respond_to_raises_load_error_returns_check_failed_without_leaking_message
    decision = Corvid::Permissions.decide(RespondToRaisesLoadErrorUser.new, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute decision.permitted?
    refute_includes decision.inspect, "synthetic-secret-detail"
  end

  def test_decide_vista_user_has_key_raises_load_error_returns_check_failed_without_leaking_message
    host = VistaHostUser.new(duz: "5001", has_key_results: {})
    def host.has_key?(_key)
      raise LoadError, "synthetic-secret-detail"
    end
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: { approve_referral: "REF KEY" })
    decision = Corvid::Permissions.decide(adapter, :approve_referral)

    assert_equal :undetermined, decision.outcome
    assert_equal :check_failed, decision.reason
    refute_includes decision.inspect, "synthetic-secret-detail"
  end

  def test_vista_user_corvid_can_rejects_capability_equality_liar_without_has_key
    host = VistaHostUser.new(duz: "5001", has_key_results: { "REF KEY" => true })
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: { approve_referral: "REF KEY" })
    liar = CapabilityEqualityLiar.new(:approve_referral)

    refute Corvid::Permissions::CAPABILITIES.include?(liar)
    assert_equal false, adapter.corvid_can?(liar)
    assert_empty host.has_key_calls
  end

  def test_vista_user_new_rejects_string_subclass_key_name_that_cannot_be_frozen_copy
    host = VistaHostUser.new(duz: "5001", has_key_results: {})
    bad_name = MutableStringSubclass.new("REF KEY")

    assert_raises(ArgumentError) do
      Corvid::Permissions::VistaUser.new(host, security_keys: { approve_referral: bad_name })
    end
  end

  def test_vista_user_corvid_can_nil_when_duz_integer_liar_not_real_integer
    host = VistaHostUser.new(duz: IntegerDuzLiar.new, has_key_results: { "REF KEY" => true })
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: { approve_referral: "REF KEY" })

    assert_nil adapter.corvid_can?(:approve_referral)
    assert_empty host.has_key_calls
  end

  def test_vista_user_corvid_can_nil_when_duz_is_string_subclass
    host = VistaHostUser.new(duz: StringDuzSubclass.new, has_key_results: { "REF KEY" => true })
    adapter = Corvid::Permissions::VistaUser.new(host, security_keys: { approve_referral: "REF KEY" })

    assert_nil adapter.corvid_can?(:approve_referral)
    assert_empty host.has_key_calls
  end

  def test_vista_user_unknown_capability_symbol_liar_raises_argument_error_without_leaking_payload
    host = VistaHostUser.new(duz: "5001", has_key_results: {})
    leaky_key = SymbolKeyLiar.new

    refute Corvid::Permissions::CAPABILITIES.include?(leaky_key)
    error = assert_raises(ArgumentError) do
      Corvid::Permissions::VistaUser.new(host, security_keys: { leaky_key => "KEY" })
    end
    refute_includes error.message, "synthetic-leak-payload"
  end

  def test_guard_no_duz_or_has_key_outside_vista_user_adapter
    repo_root = File.expand_path("../..", __dir__)
    allowed = File.expand_path("lib/corvid/permissions/vista_user.rb", repo_root)
    offenders = []

    %w[app lib].each do |root|
      Dir.glob(File.join(repo_root, root, "**", "*.rb")).sort.each do |path|
        source = File.read(path, encoding: "UTF-8")
        next unless source.match?(/\.duz\b/) || source.include?("has_key?(")

        offenders << path unless File.expand_path(path) == allowed
      end
    end

    assert_empty offenders,
      "only lib/corvid/permissions/vista_user.rb may reference .duz or has_key?(:\n#{offenders.join("\n")}"
  end
end
