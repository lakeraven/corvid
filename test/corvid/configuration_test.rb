# frozen_string_literal: true

require "minitest/autorun"
require "active_support/core_ext/numeric/time"
require "active_support/core_ext/object/json"
require "yaml"
require "corvid/configuration"

class Corvid::ConfigurationTest < Minitest::Test
  def setup
    Corvid.reset_configuration!
  end

  def teardown
    Corvid.reset_configuration!
  end

  # -- Configuration object ---------------------------------------------------

  def test_configuration_returns_a_singleton
    assert_same Corvid.configuration, Corvid.configuration
  end

  def test_reset_configuration_replaces_singleton
    original = Corvid.configuration
    Corvid.reset_configuration!
    refute_same original, Corvid.configuration
  end

  def test_configure_yields_configuration
    yielded = nil
    Corvid.configure { |c| yielded = c }
    assert_same Corvid.configuration, yielded
  end

  # -- adapter ----------------------------------------------------------------

  def test_adapter_starts_nil
    assert_nil Corvid.adapter
  end

  def test_adapter_can_be_set
    fake_adapter = Object.new
    Corvid.configure { |c| c.adapter = fake_adapter }
    assert_same fake_adapter, Corvid.adapter
  end

  # -- edi_adapter -----------------------------------------------------------

  def test_edi_adapter_starts_nil
    assert_nil Corvid.edi_adapter
  end

  def test_edi_adapter_can_be_set
    fake_edi = Object.new
    Corvid.configure { |c| c.edi_adapter = fake_edi }
    assert_same fake_edi, Corvid.edi_adapter
  end

  def test_edi_adapter_resets_with_configuration
    Corvid.configure { |c| c.edi_adapter = Object.new }
    Corvid.reset_configuration!
    assert_nil Corvid.edi_adapter
  end

  # -- phi_sanitizer fail-safe default ---------------------------------------

  def test_phi_sanitizer_default_is_fail_safe_redact_all
    # Per ADR 0003: forgetting to configure must NOT increase PHI exposure.
    # Default replaces all input with [REDACTED] until host wires a real one.
    assert_equal "[REDACTED]", Corvid.sanitize_phi("Patient Doe, Jane")
    assert_equal "[REDACTED]", Corvid.sanitize_phi("SSN: 123-45-6789")
    assert_equal "[REDACTED]", Corvid.sanitize_phi(nil)
  end

  def test_phi_sanitizer_can_be_replaced
    Corvid.configure do |c|
      c.phi_sanitizer = ->(msg) { msg.to_s.gsub(/\d/, "X") }
    end
    assert_equal "SSN: XXX-XX-XXXX", Corvid.sanitize_phi("SSN: 123-45-6789")
  end

  # -- on_provenance hook -----------------------------------------------------

  def test_on_provenance_starts_nil
    assert_nil Corvid.configuration.on_provenance
  end

  def test_on_provenance_can_be_set
    captured = nil
    Corvid.configure do |c|
      c.on_provenance = ->(**attrs) { captured = attrs }
    end
    Corvid.configuration.on_provenance.call(target_type: "Corvid::Case", target_id: "1")
    assert_equal({ target_type: "Corvid::Case", target_id: "1" }, captured)
  end

  def test_on_provenance_safe_to_call_when_unset
    # Hosts that don't need provenance can leave the hook nil.
    # Engine code uses safe-nav: Corvid.configuration.on_provenance&.call(...)
    assert_nil Corvid.configuration.on_provenance
  end

  # -- fetch_provenance hook --------------------------------------------------

  def test_fetch_provenance_default_returns_empty_array
    result = Corvid.configuration.fetch_provenance.call(
      target_type: "Corvid::Case", target_id: "1"
    )
    assert_equal [], result
  end

  def test_fetch_provenance_can_be_replaced
    Corvid.configure do |c|
      c.fetch_provenance = ->(**) { [ { activity: "CREATE" } ] }
    end
    result = Corvid.configuration.fetch_provenance.call(target_type: "x", target_id: "y")
    assert_equal [ { activity: "CREATE" } ], result
  end

  # -- alternate_resource_check_max_age (#640) ------------------------------

  def test_alternate_resource_check_max_age_defaults
    max_age = Corvid.configuration.alternate_resource_check_max_age

    assert max_age.frozen?
    assert_equal 30.days, max_age.fetch("medicaid")
    %w[medicare_a medicare_b medicare_d].each do |type|
      assert_equal 90.days, max_age.fetch(type)
    end

    other_types = Corvid::Configuration::ALTERNATE_RESOURCE_TYPES - %w[medicaid medicare_a medicare_b medicare_d]
    other_types.each do |type|
      assert_equal 90.days, max_age.fetch(type), "expected 90.days default for #{type}"
    end
  end

  def test_alternate_resource_check_max_age_can_be_overridden_per_type
    Corvid.configure do |c|
      c.alternate_resource_check_max_age = { "medicaid" => 14.days }
    end

    max_age = Corvid.configuration.alternate_resource_check_max_age
    assert_equal 14.days, max_age.fetch("medicaid")
    assert_equal 90.days, max_age.fetch("medicare_a")
    assert_equal 90.days, max_age.fetch("private_insurance")
  end

  def test_alternate_resource_check_max_age_rejects_non_duration_values
    error = assert_raises(ArgumentError) do
      Corvid.configure { |c| c.alternate_resource_check_max_age = { "medicaid" => 30 } }
    end
    assert_match(/duration/i, error.message)
  end

  def test_alternate_resource_check_max_age_rejects_non_positive_duration
    error = assert_raises(ArgumentError) do
      Corvid.configure { |c| c.alternate_resource_check_max_age = { "medicaid" => 0.days } }
    end
    assert_match(/positive/i, error.message)
  end

  def test_alternate_resource_check_max_age_normalizes_symbol_keys_to_strings
    Corvid.configure { |c| c.alternate_resource_check_max_age = { medicaid: 7.days } }

    max_age = Corvid.configuration.alternate_resource_check_max_age
    assert_equal 7.days, max_age.fetch("medicaid")
  end

  def test_alternate_resource_check_max_age_rejects_unknown_resource_type_keys
    assert_raises(ArgumentError) do
      Corvid.configure { |c| c.alternate_resource_check_max_age = { "medicaidd" => 7.days } }
    end

    assert_raises(ArgumentError) do
      Corvid.configure { |c| c.alternate_resource_check_max_age = { unknown: 7.days } }
    end
  end

  # -- verification snapshot keys (ADR 0008) ---------------------------------

  def test_verification_snapshot_keys_defaults_to_empty_hash
    assert_equal({}, Corvid.configuration.verification_snapshot_keys)
  end

  def test_verification_snapshot_key_version_defaults_to_nil
    assert_nil Corvid.configuration.verification_snapshot_key_version
  end

  def test_configuration_inspect_does_not_reveal_snapshot_key_material
    key = "test-snapshot-key-0001-xxxxxxxxxxxxxxxx"
    Corvid.configure do |c|
      c.verification_snapshot_keys = { "v1-test" => key }
      c.verification_snapshot_key_version = "v1-test"
    end

    inspected = Corvid.configuration.inspect
    refute_includes inspected, key
    refute_includes inspected, "test-snapshot-key-0001"
  end

  def test_configuration_serialization_omits_policy_template_override_content
    Corvid.configure do |c|
      c.policy_template_overrides = {
        "tenant-a" => {
          "citation_blocks" => {
            "prc_authorization_expiry" => {
              "version" => 1,
              "status" => "filled",
              "cfr_sections" => [ "42 CFR 136.TEST" ],
              "retrieved_on" => "2026-12-01",
              "text" => "SYNTHETIC CITATION TEXT FOR TESTS"
            }
          }
        }
      }
    end

    config = Corvid.configuration
    leak_targets = [
      config.inspect,
      config.as_json.to_s,
      config.to_json,
      config.to_yaml
    ]
    leak_targets.each do |serialized|
      refute_includes serialized, "SYNTHETIC CITATION TEXT FOR TESTS"
      refute_includes serialized, "tenant-a"
    end
  end

  def test_configuration_as_json_to_json_and_to_yaml_never_reveal_snapshot_key_material
    key = "test-snapshot-key-0001-xxxxxxxxxxxxxxxx"
    Corvid.configure do |c|
      c.verification_snapshot_keys = { "v1-test" => key }
      c.verification_snapshot_key_version = "v1-test"
    end

    config = Corvid.configuration
    serialized_forms = [
      config.as_json,
      JSON.parse(config.to_json),
      config.to_yaml
    ]

    serialized_forms.each do |serialized|
      refute_includes serialized.to_s, key
      refute_includes serialized.to_s, "test-snapshot-key-0001"
    end
  end

  # -- prc_policy_parameters --------------------------------------------------

  def test_default_prc_policy_parameters_constant
    expected = { "notification_window_hours" => 72 }
    assert_equal expected, Corvid::Configuration::DEFAULT_PRC_POLICY_PARAMETERS
    assert Corvid::Configuration::DEFAULT_PRC_POLICY_PARAMETERS.frozen?
  end

  def test_prc_policy_parameters_default_when_unconfigured
    params = Corvid.configuration.prc_policy_parameters

    assert_equal({ "notification_window_hours" => 72 }, params)
    assert params.frozen?
  end

  def test_prc_policy_parameters_accepts_valid_string_key_override
    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    params = Corvid.configuration.prc_policy_parameters
    assert_equal({ "notification_window_hours" => 48 }, params)
    assert params.frozen?
  end

  def test_prc_policy_parameters_accepts_symbol_keys_stored_as_strings
    Corvid.configuration.prc_policy_parameters = { notification_window_hours: 48 }

    params = Corvid.configuration.prc_policy_parameters
    assert_equal({ "notification_window_hours" => 48 }, params)
    assert params.frozen?
  end

  def test_invalid_policy_parameters_is_argument_error_subclass
    assert_operator Corvid::Configuration::InvalidPolicyParameters, :<, ArgumentError
  end

  def test_prc_policy_parameters_rejects_non_hash
    [ nil, [], "notification_window_hours: 72" ].each do |bad|
      assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
        Corvid.configuration.prc_policy_parameters = bad
      end
    end
  end

  def test_prc_policy_parameters_rejects_missing_notification_window_hours_key
    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = {}
    end
    assert_match(/notification_window_hours/i, error.message)
  end

  def test_prc_policy_parameters_rejects_unknown_keys
    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = {
        "notification_window_hours" => 72,
        "notification_window_days" => 3
      }
    end
    refute_match(/notification_window_hours.*missing/i, error.message)
    assert_match(/notification_window_days|unknown/i, error.message)
  end

  def test_prc_policy_parameters_rejects_nil_notification_window_hours
    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => nil }
    end
    assert_match(/notification_window_hours/i, error.message)
  end

  def test_prc_policy_parameters_rejects_unparseable_notification_window_hours
    [ "72", 72.0, true, 3.days ].each do |bad|
      error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
        Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => bad }
      end
      assert_match(/notification_window_hours/i, error.message)
    end
  end

  def test_prc_policy_parameters_rejects_out_of_range_notification_window_hours
    [ 0, -24, 744 ].each do |bad|
      error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
        Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => bad }
      end
      assert_match(/notification_window_hours/i, error.message)
    end
  end

  def test_prc_policy_parameters_rejects_non_whole_day_notification_window_hours
    [ 36, 71 ].each do |bad|
      error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
        Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => bad }
      end
      assert_match(/notification_window_hours/i, error.message)
    end
  end

  def test_prc_policy_parameters_accepts_range_boundaries
    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 24 }
    assert_equal 24, Corvid.configuration.prc_policy_parameters.fetch("notification_window_hours")

    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 720 }
    assert_equal 720, Corvid.configuration.prc_policy_parameters.fetch("notification_window_hours")
  end

  def test_prc_policy_parameters_reader_raises_after_failed_assignment
    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    first_error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 0 }
    end

    second_error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
    assert_equal first_error.message, second_error.message

    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 120 }
    assert_equal({ "notification_window_hours" => 120 }, Corvid.configuration.prc_policy_parameters)
  end

  def test_prc_policy_parameters_reset_configuration_restores_defaults
    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }
    Corvid.reset_configuration!
    assert_equal({ "notification_window_hours" => 72 }, Corvid.configuration.prc_policy_parameters)
  end

  def test_configuration_as_json_omits_prc_policy_parameters
    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    keys = Corvid.configuration.as_json.keys
    assert_equal %w[verification_snapshot_key_versions verification_snapshot_key_version].sort, keys.sort
    refute_includes keys, "notification_window_hours"
    refute_includes keys, "prc_policy_parameters"
  end

  def test_prc_policy_parameters_key_to_s_error_surfaces_invalid_policy_parameters
    key = Object.new
    def key.to_s
      raise RuntimeError, "synthetic-secret-detail"
    end

    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = { key => 72 }
    end
    refute_match(/synthetic-secret-detail/, error.message)

    reader_error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
    refute_match(/synthetic-secret-detail/, reader_error.message)
  end

  def test_prc_policy_parameters_basic_object_value_surfaces_invalid_policy_parameters
    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = {
        "notification_window_hours" => BasicObject.new
      }
    end
    refute_match(/synthetic-secret-detail/, error.message)

    reader_error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
    refute_match(/synthetic-secret-detail/, reader_error.message)
  end

  def test_prc_policy_parameters_hash_iteration_error_surfaces_invalid_policy_parameters
    broken_hash_class = Class.new(Hash) do
      def each_with_object(_accum)
        raise IOError, "synthetic-secret-detail"
      end

      def each
        raise IOError, "synthetic-secret-detail"
      end
    end
    bad = broken_hash_class.new
    bad["notification_window_hours"] = 72

    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = bad
    end
    refute_match(/synthetic-secret-detail/, error.message)

    reader_error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
    refute_match(/synthetic-secret-detail/, reader_error.message)
  end

  def test_prc_policy_parameters_rejects_value_that_lies_about_integer_class
    fake_integer = Object.new
    def fake_integer.class
      Integer
    end
    def fake_integer.<=>(other)
      72 <=> other
    end
    def fake_integer.%(other)
      0
    end
    def fake_integer./(other)
      1
    end
    def fake_integer.coerce(other)
      [ other, 72 ]
    end

    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => fake_integer }
    end
    assert_match(/notification_window_hours/i, error.message)

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
  end

  def test_prc_policy_parameters_unknown_key_message_bounded
    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = {
        "notification_window_hours" => 72,
        ("x" * 500) => 1
      }
    end
    assert_operator error.message.length, :<, 200
  end

  def test_prc_policy_parameters_key_to_s_not_implemented_error_still_latches
    key = Object.new
    def key.to_s
      raise NotImplementedError, "synthetic-detail"
    end

    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    begin
      Corvid.configuration.prc_policy_parameters = { key => 72 }
    rescue Exception # rubocop:disable Lint/RescueException
    end

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
  end

  def test_prc_policy_parameters_key_to_s_bare_exception_still_latches
    key = Object.new
    def key.to_s
      raise Exception, "synthetic-detail"
    end

    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    begin
      Corvid.configuration.prc_policy_parameters = { key => 72 }
    rescue Exception # rubocop:disable Lint/RescueException
    end

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
  end

  def test_prc_policy_parameters_key_to_s_nested_invalid_policy_parameters_message_still_latches
    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    bad = Class.new(Corvid::Configuration::InvalidPolicyParameters) { def message = raise("synthetic-nested") }

    key = Object.new
    key.define_singleton_method(:to_s) { raise bad }

    begin
      Corvid.configuration.prc_policy_parameters = { key => 72 }
    rescue Exception # rubocop:disable Lint/RescueException
    end

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
  end

  def test_prc_policy_parameters_key_to_s_throw_still_latches
    key = Object.new
    def key.to_s
      throw :synthetic_out
    end

    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    catch(:synthetic_out) do
      Corvid.configuration.prc_policy_parameters = { key => 72 }
    end

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
  end

  def test_prc_policy_parameters_interleaved_inner_publish_then_not_implemented_error_latches
    config = Corvid.configuration
    key = Object.new
    key.define_singleton_method(:to_s) do
      config.prc_policy_parameters = { "notification_window_hours" => 48 }
      raise NotImplementedError, "synthetic-detail"
    end

    begin
      config.prc_policy_parameters = { key => 72 }
    rescue Exception # rubocop:disable Lint/RescueException
    end

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      config.prc_policy_parameters
    end
  end

  def test_prc_policy_parameters_interleaved_inner_publish_then_throw_latches
    config = Corvid.configuration
    key = Object.new
    key.define_singleton_method(:to_s) do
      config.prc_policy_parameters = { "notification_window_hours" => 48 }
      throw :synthetic_out
    end

    catch(:synthetic_out) do
      config.prc_policy_parameters = { key => 72 }
    end

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      config.prc_policy_parameters
    end
  end

  def test_prc_policy_parameters_interleaved_inner_publish_then_standard_error_latches
    config = Corvid.configuration
    key = Object.new
    key.define_singleton_method(:to_s) do
      config.prc_policy_parameters = { "notification_window_hours" => 48 }
      raise ArgumentError, "synthetic-detail"
    end

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      config.prc_policy_parameters = { key => 72 }
    end

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      config.prc_policy_parameters
    end
  end

  def test_prc_policy_parameters_valid_assignment_after_interleaved_abort_clears_latch
    config = Corvid.configuration
    key = Object.new
    key.define_singleton_method(:to_s) do
      config.prc_policy_parameters = { "notification_window_hours" => 48 }
      raise NotImplementedError, "synthetic-detail"
    end

    begin
      config.prc_policy_parameters = { key => 72 }
    rescue Exception # rubocop:disable Lint/RescueException
    end

    config.prc_policy_parameters = { "notification_window_hours" => 96 }

    assert_equal 96, config.prc_policy_parameters["notification_window_hours"]
  end

  def test_prc_policy_parameters_duplicate_long_key_message_bounded
    long = "x" * 5000
    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = { long => 1, long.to_sym => 2 }
    end
    assert_match(/duplicate/i, error.message)
    assert_operator error.message.length, :<, 300

    reader_error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
    assert_operator reader_error.message.length, :<, 300
  end

  def test_prc_policy_parameters_duplicate_newline_key_message_sanitized
    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = { "dup\nkey" => 1, :"dup\nkey" => 2 }
    end
    assert_match(/duplicate/i, error.message)
    refute_match(/\ndup/, error.message)
    refute_includes error.message, "dup\nkey"

    reader_error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
    refute_includes reader_error.message, "dup\nkey"
  end

  def test_prc_policy_parameters_non_hash_long_class_name_message_bounded
    klass = Class.new
    def klass.name
      "Z" * 5000
    end
    value = klass.new

    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = value
    end
    assert_operator error.message.length, :<, 300

    reader_error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
    assert_operator reader_error.message.length, :<, 300
  end

  def test_prc_policy_parameters_key_to_s_invalid_policy_parameters_message_bounded
    long_message = "m" * 5000
    key = Object.new
    key.define_singleton_method(:to_s) do
      raise Corvid::Configuration::InvalidPolicyParameters, long_message
    end

    Corvid.configuration.prc_policy_parameters = { "notification_window_hours" => 48 }

    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = { key => 72 }
    end
    assert_operator error.message.length, :<, 300

    reader_error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
    assert_operator reader_error.message.length, :<, 300
  end

  def test_prc_policy_parameters_host_error_message_raising_to_s_object_bounded_and_causeless
    bad = Object.new
    bad.define_singleton_method(:to_s) { raise "z" * 5000 }

    assert_non_string_host_message_rejected(bad, "zzzz")
  end

  def test_prc_policy_parameters_host_error_message_basic_object_bounded_and_causeless
    assert_non_string_host_message_rejected(BasicObject.new, nil)
  end

  def test_prc_policy_parameters_host_error_message_integer_bounded_and_causeless
    assert_non_string_host_message_rejected(424_242, "424242")
  end

  def test_prc_policy_parameters_host_error_message_long_utf16le_bounded_and_causeless
    assert_encoded_host_message_rejected(("x" * 5000).encode("UTF-16LE"))
  end

  def test_prc_policy_parameters_host_error_message_long_utf32be_bounded_and_causeless
    assert_encoded_host_message_rejected(("x" * 5000).encode("UTF-32BE"))
  end

  def test_prc_policy_parameters_host_error_message_short_utf16le_bounded_and_causeless
    assert_encoded_host_message_rejected("synthetic-short".encode("UTF-16LE"))
  end

  def test_prc_policy_parameters_host_error_hostile_name_standard_error_utf16le
    assert_hostile_name_host_error_rejected(:standard, hostile_name_utf16le)
  end

  def test_prc_policy_parameters_host_error_hostile_name_standard_error_raising_index
    assert_hostile_name_host_error_rejected(:standard, hostile_name_raising_index)
  end

  def test_prc_policy_parameters_host_error_hostile_name_standard_error_long
    assert_hostile_name_host_error_rejected(:standard, "x" * 5000)
  end

  def test_prc_policy_parameters_host_error_hostile_name_standard_error_invalid_utf8
    assert_hostile_name_host_error_rejected(:standard, hostile_name_invalid_utf8)
  end

  def test_prc_policy_parameters_host_error_hostile_name_non_string_message_utf16le
    assert_hostile_name_host_error_rejected(:non_string_message, hostile_name_utf16le)
  end

  def test_prc_policy_parameters_host_error_hostile_name_non_string_message_raising_index
    assert_hostile_name_host_error_rejected(:non_string_message, hostile_name_raising_index)
  end

  def test_prc_policy_parameters_host_error_hostile_name_non_string_message_long
    assert_hostile_name_host_error_rejected(:non_string_message, "x" * 5000)
  end

  def test_prc_policy_parameters_host_error_hostile_name_non_string_message_invalid_utf8
    assert_hostile_name_host_error_rejected(:non_string_message, hostile_name_invalid_utf8)
  end

  def test_prc_policy_parameters_interleaved_inner_publish_then_not_implemented_error_propagates
    config = Corvid.configuration
    key = Object.new
    key.define_singleton_method(:to_s) do
      config.prc_policy_parameters = { "notification_window_hours" => 48 }
      raise NotImplementedError, "synthetic-detail"
    end

    assert_raises(NotImplementedError) do
      config.prc_policy_parameters = { key => 72 }
    end

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      config.prc_policy_parameters
    end
  end

  private

  # A host subclass of InvalidPolicyParameters whose #message is a String in
  # a non-ASCII-compatible encoding, raised from a hash key's #to_s.
  def assert_encoded_host_message_rejected(message_value)
    host_class = Class.new(Corvid::Configuration::InvalidPolicyParameters) do
      define_method(:message) { message_value }
    end
    key = Object.new
    key.define_singleton_method(:to_s) { raise host_class }

    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = { key => 72 }
    end
    assert_nil error.cause
    assert_operator error.message.length, :<, 200
    assert error.message.encoding.ascii_compatible?

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
  end

  # A host subclass of InvalidPolicyParameters whose #message returns a
  # non-String, raised from a hash key's #to_s.
  def assert_non_string_host_message_rejected(message_value, host_text)
    host_class = Class.new(Corvid::Configuration::InvalidPolicyParameters) do
      define_method(:message) { message_value }
    end
    key = Object.new
    key.define_singleton_method(:to_s) { raise host_class }

    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = { key => 72 }
    end
    assert_nil error.cause
    assert_operator error.message.length, :<, 200
    refute_includes error.message, host_text if host_text

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
  end

  def hostile_name_utf16le
    "synth\u00e9".encode("UTF-16LE")
  end

  def hostile_name_invalid_utf8
    "synth\xFF".dup.force_encoding("UTF-8")
  end

  def hostile_name_raising_index
    bad_part = Object.new
    bad_part.define_singleton_method(:to_s) { raise "synthetic-index-detail" }
    name_class = Class.new(String) do
      define_method(:[]) { |*_args| bad_part }
    end
    name_class.new("synthetic-name")
  end

  # A host error class (a StandardError subclass, or an InvalidPolicyParameters
  # subclass whose #message is a non-String) whose overridable .name is hostile,
  # raised from a hash key's #to_s.
  def assert_hostile_name_host_error_rejected(kind, hostile_name)
    host_class =
      if kind == :standard
        Class.new(ArgumentError)
      else
        Class.new(Corvid::Configuration::InvalidPolicyParameters) do
          define_method(:message) { 424_242 }
        end
      end
    host_class.define_singleton_method(:name) { hostile_name }
    key = Object.new
    key.define_singleton_method(:to_s) { raise host_class, "synthetic-host-detail" }

    error = assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters = { key => 72 }
    end
    assert_nil error.cause
    assert_operator error.message.length, :<, 200
    assert error.message.encoding.ascii_compatible?
    assert error.message.valid_encoding?
    refute_includes error.message, "synthetic-host-detail"

    assert_raises(Corvid::Configuration::InvalidPolicyParameters) do
      Corvid.configuration.prc_policy_parameters
    end
  end
end
