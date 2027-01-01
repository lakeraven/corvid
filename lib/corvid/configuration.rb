# frozen_string_literal: true

require "active_support/json"
require "tzinfo"
require "corvid/terminology/expansion_error"
require "corvid/terminology/registry"

module Corvid
  # Engine configuration. Hosts wire this in an initializer:
  #
  #   Corvid.configure do |c|
  #     # FHIR_BASE_URL must be path-qualified, for example
  #     # https://fhir.vendor.example/r4. Bearer tokens and search next
  #     # links are scoped to that base path.
  #     c.adapter = Corvid::Adapters::FhirAdapter.new(base_url: ENV["FHIR_BASE_URL"])
  #     # Optional. When unset, Corvid.vault_text_gateway builds a
  #     # VaultTextGateway that resolves Corvid.adapter on each call.
  #     # The gateway must be assigned from
  #     # Rails.application.config.to_prepare { ... } (or omitted for the
  #     # default), not directly in the initializer. The class lives in
  #     # app/services and is not loadable there.
  #     c.phi_sanitizer = ->(msg) { PhiSanitizer.redact(msg) }
  #     c.on_provenance = ->(**attrs) { Provenance.create!(**attrs) }
  #     c.fetch_provenance = ->(**attrs) { Provenance.where(**attrs).to_a }
  #     # HMAC keys for verification snapshot fingerprints (ADR 0008).
  #     # Hosts load these from a secret store. The database records only
  #     # the key version, never the key bytes.
  #     c.verification_snapshot_keys = {
  #       "2026-10" => secret_store.fetch("corvid/verification-snapshot/2026-10")
  #     }
  #     c.verification_snapshot_key_version = "2026-10"
  #     c.policy_template_overrides = { "tenant-a" => { "citation_blocks" => {} } }
  #     c.prc_policy_parameters = { "notification_window_hours" => 72 }
  #   end
  #
  # Per ADR 0003, phi_sanitizer defaults to fail-safe redact-all so that
  # forgetting to configure it does not increase PHI exposure.
  #
  # #inspect lists verification snapshot key versions and does not reveal
  # key material. #as_json, #to_json, and #to_yaml emit those same redacted
  # fields and omit key bytes. Policy template overrides and PRC policy
  # parameters are omitted from those forms as well. terminology_registry
  # is omitted too: it is an in-memory registry hosts fill at runtime, and
  # its contents are not configuration to serialize. An invalid
  # prc_policy_parameters assignment is remembered: the reader raises
  # InvalidPolicyParameters until a later valid assignment or
  # Corvid.reset_configuration!. Any abort during validation is remembered
  # the same way, including a non-StandardError exception or a throw. A
  # StandardError other than InvalidPolicyParameters names only the error
  # class. An InvalidPolicyParameters whose message cannot be read, is
  # not a String, or is a String in a non-ASCII-compatible or invalid
  # encoding names only the error class as well. Host-supplied text (an
  # error message or an error class's .name) is used only as a plain
  # String copy in a valid, ASCII-compatible encoding; any other class
  # name reads "object", and if even the class-name message cannot be
  # built a fixed "could not be validated" message is used. Every raised
  # or latched message stays under 200 characters.
  class Configuration
    # Shipped PRC policy parameters. A host that assigns a hash must include
    # every key; missing keys are not filled from this default. The reader
    # returns this frozen hash only when nothing has been assigned.
    DEFAULT_PRC_POLICY_PARAMETERS = { "notification_window_hours" => 72 }.freeze

    class InvalidPolicyParameters < ArgumentError; end

    # Frozen record of a rejected assignment. The configuration publishes
    # either this or a frozen parameter Hash, through one instance variable.
    class PrcPolicyParametersRejection
      attr_reader :message

      def initialize(message)
        @message = message.dup.freeze
        freeze
      end
    end
    private_constant :PrcPolicyParametersRejection

    # One entry per parameter. Later parameters are another entry here.
    # type is checked with Module#=== (see #prc_policy_type?).
    # range is inclusive. divisible_by, when set, requires value % n == 0.
    PRC_POLICY_PARAMETER_SCHEMA = {
      "notification_window_hours" => {
        type: Integer,
        range: 24..720,
        divisible_by: 24,
        unit: "number of hours",
        divisible_reason: "a whole number of days"
      }.freeze
    }.freeze

    # Unknown-key failures name at most UNKNOWN_PRC_POLICY_KEYS_NAMED keys.
    # Key names, unknown or duplicate, are truncated to
    # UNKNOWN_PRC_POLICY_KEY_CHARS and inspected. Class names in messages
    # are truncated to PRC_POLICY_CLASS_NAME_CHARS and are not
    # inspect-escaped. Every raised or latched message stays under
    # UNKNOWN_PRC_POLICY_MESSAGE_LIMIT characters.
    UNKNOWN_PRC_POLICY_KEYS_NAMED = 3
    UNKNOWN_PRC_POLICY_KEY_CHARS = 40
    UNKNOWN_PRC_POLICY_MESSAGE_LIMIT = 200
    PRC_POLICY_CLASS_NAME_CHARS = 40
    PRC_POLICY_UNVALIDATED_MESSAGE = "prc_policy_parameters could not be validated"
    private_constant :UNKNOWN_PRC_POLICY_KEYS_NAMED, :UNKNOWN_PRC_POLICY_KEY_CHARS,
                     :UNKNOWN_PRC_POLICY_MESSAGE_LIMIT, :PRC_POLICY_CLASS_NAME_CHARS,
                     :PRC_POLICY_UNVALIDATED_MESSAGE

    # Alternate-resource types whose check freshness is configurable (#640).
    # Duplicated so configuration can boot without loading app models.
    # test/models/corvid/alternate_resource_check_test.rb keeps this aligned with
    # AlternateResourceCheck::RESOURCE_TYPES.
    ALTERNATE_RESOURCE_TYPES = %w[
      medicare_a medicare_b medicare_d medicaid va_benefits
      private_insurance workers_comp auto_insurance liability_coverage
      state_program tribal_program charity_care
    ].freeze

    attr_accessor :adapter, :edi_adapter, :phi_sanitizer, :on_provenance, :fetch_provenance
    attr_accessor :verification_snapshot_keys, :verification_snapshot_key_version
    attr_accessor :vault_text_gateway
    attr_accessor :terminology_registry
    # Provider notice email (corvid#1275). nil leaves the feature off.
    # When set, a Hash with:
    #   from: sender address String
    #   sending_program: single-line String used as the mail subject
    #   contact: ->(referral) returning one plain address, or nil
    #   link_url: ->(token:, tenant:) returning an https URL that contains the token
    #   link_ttl: positive ActiveSupport::Duration
    attr_accessor :provider_notice
    # FHIR base URL of the terminology server behind Terminology::Translator.
    # Unset leaves every translation undetermined.
    attr_accessor :terminology_translate_url, :terminology_translate_timeout
    attr_reader :policy_template_overrides
    attr_reader :decision_time_days, :facility_time_zones

    def initialize
      @adapter = nil
      @edi_adapter = nil
      @vault_text_gateway = nil
      # Fail-safe redact-all default. Hosts MUST replace this with a real
      # sanitizer for human-readable error messages.
      @phi_sanitizer = ->(_msg) { "[REDACTED]" }
      @on_provenance = nil
      @fetch_provenance = ->(**) { [] }
      @verification_snapshot_keys = {}
      @verification_snapshot_key_version = nil
      @policy_template_overrides = {}.freeze
      # nil means never assigned: the reader returns the shipped default.
      # A later assignment publishes either a frozen Hash or a frozen
      # PrcPolicyParametersRejection, in one write.
      @prc_policy_parameters = nil
      @decision_time_days = {}.freeze
      @facility_time_zones = {}.freeze
      @terminology_registry = Terminology::Registry.new
      @terminology_translate_url = nil
      @terminology_translate_timeout = 10
      @provider_notice = nil
    end

    def inspect
      "#<#{self.class.name} verification_snapshot_key_versions=#{snapshot_key_versions.inspect} " \
        "verification_snapshot_key_version=#{verification_snapshot_key_version.inspect}>"
    end

    def as_json(*)
      redacted_serialization
    end

    def to_json(*)
      as_json(*).to_json(*)
    end

    def encode_with(coder)
      redacted_serialization.each do |field, value|
        coder[field] = value
      end
    end

    # Frozen resource_type => Duration. Host overrides merge over the defaults.
    # Override keys are stored as strings and must be alternate resource types.
    def alternate_resource_check_max_age
      overrides = max_age_overrides
      defaults = self.class.default_alternate_resource_check_max_age
      return defaults if overrides.empty?

      defaults.merge(overrides).freeze
    end

    def alternate_resource_check_max_age=(overrides)
      @alternate_resource_check_max_age_overrides = validated_max_ages(overrides)
    end

    # Shape only: keys are stringified and the tree is frozen. Letter text is
    # checked when a letter renders, so booting configuration stays plain Ruby.
    def policy_template_overrides=(overrides)
      raise ArgumentError, "policy_template_overrides must be a Hash" unless overrides.is_a?(Hash)

      @policy_template_overrides = deep_stringify_and_freeze(overrides)
    end

    # Frozen string-keyed hash. Unconfigured returns the shipped default.
    # A rejected assignment stays rejected: the reader raises that same
    # InvalidPolicyParameters until a later valid assignment. The state is
    # one instance variable, read once.
    def prc_policy_parameters
      state = @prc_policy_parameters
      raise InvalidPolicyParameters, state.message if state.is_a?(PrcPolicyParametersRejection)

      state || DEFAULT_PRC_POLICY_PARAMETERS
    end

    # Success stores the frozen hash in one write. A rescued StandardError
    # is re-raised as InvalidPolicyParameters with cause nil after that
    # rejection is stored. A local flag records whether this call itself
    # wrote the validated hash or its rejection; it turns true only after
    # that write. ensure latches whenever the flag is false, whatever another
    # assignment published meanwhile, so an aborted call fails closed. A
    # non-StandardError exception or a throw propagates after that latch.
    def prc_policy_parameters=(value)
      published = false
      begin
        validated = validated_prc_policy_parameters(value)
        @prc_policy_parameters = validated
        published = true
        validated
      rescue StandardError => error
        bounded = record_prc_policy_parameters_rejection(prc_policy_parameters_rejection_message(error))
        published = true
        raise InvalidPolicyParameters.new(bounded), cause: nil
      ensure
        # A rejection counts as published only after the recorder has stored it.
        record_prc_policy_parameters_rejection(PRC_POLICY_UNVALIDATED_MESSAGE) unless published
      end
    end

    # {tenant => {program_code => positive Integer}}. Keys are stringified
    # and the tree is deep-frozen. A missing tenant or program is
    # unconfigured, never a default number of days.
    def decision_time_days=(value)
      @decision_time_days = validated_decision_time_days(value)
    end

    # {tenant => {facility or nil => IANA zone name}}. Keys are stringified
    # except a nil facility key, which stays nil. A missing zone is
    # unconfigured, never a default time zone.
    def facility_time_zones=(value)
      @facility_time_zones = validated_facility_time_zones(value)
    end

    def self.default_alternate_resource_check_max_age
      @default_alternate_resource_check_max_age ||= ALTERNATE_RESOURCE_TYPES.to_h { |type|
        [ type, type == "medicaid" ? 30.days : 90.days ]
      }.freeze
    end

    private

    def redacted_serialization
      {
        "verification_snapshot_key_versions" => snapshot_key_versions,
        "verification_snapshot_key_version" => verification_snapshot_key_version
      }
    end

    def snapshot_key_versions
      keys = verification_snapshot_keys
      return [] unless keys.respond_to?(:keys)

      keys.keys
    end

    def max_age_overrides
      return {} unless defined?(@alternate_resource_check_max_age_overrides)

      @alternate_resource_check_max_age_overrides
    end

    # Symbol keys become strings. Unknown types, non-durations, and
    # non-positive durations are rejected.
    def validated_max_ages(overrides)
      overrides.to_h { |key, value|
        type = key.to_s
        unless ALTERNATE_RESOURCE_TYPES.include?(type)
          raise ArgumentError, "unknown alternate resource type: #{type}"
        end
        unless value.is_a?(ActiveSupport::Duration)
          raise ArgumentError, "alternate resource check max age must be a duration"
        end
        unless value.positive?
          raise ArgumentError, "alternate resource check max age must be positive"
        end

        [ type, value ]
      }.freeze
    end

    def deep_stringify_and_freeze(value)
      case value
      when Hash
        value.each_with_object({}) { |(key, nested), copy|
          copy[key.to_s] = deep_stringify_and_freeze(nested)
        }.freeze
      when Array
        value.map { |nested| deep_stringify_and_freeze(nested) }.freeze
      when String
        value.frozen? ? value : value.dup.freeze
      else
        value
      end
    end

    def validated_prc_policy_parameters(value)
      raw = stringify_prc_policy_parameters(value)
      reject_unknown_prc_policy_keys(raw)
      reject_missing_prc_policy_keys(raw)

      PRC_POLICY_PARAMETER_SCHEMA.each_with_object({}) { |(name, spec), built|
        built[name] = validated_prc_policy_value(name, spec, raw.fetch(name))
      }.freeze
    end

    def stringify_prc_policy_parameters(value)
      unless prc_policy_parameters_hash?(value)
        raise InvalidPolicyParameters,
          "prc_policy_parameters must be a Hash, got #{safe_class_name(value)}"
      end

      value.each_with_object({}) do |(key, param_value), copy|
        name = key.to_s
        if copy.key?(name)
          raise InvalidPolicyParameters, "prc_policy_parameters: duplicate key #{bounded_prc_policy_key(name)}"
        end

        copy[name] = param_value
      end
    end

    def reject_unknown_prc_policy_keys(raw)
      unknown = raw.keys - PRC_POLICY_PARAMETER_SCHEMA.keys
      return if unknown.empty?

      raise InvalidPolicyParameters, "prc_policy_parameters: #{unknown_prc_policy_keys_detail(unknown)}"
    end

    def reject_missing_prc_policy_keys(raw)
      missing = PRC_POLICY_PARAMETER_SCHEMA.keys - raw.keys
      return if missing.empty?

      raise InvalidPolicyParameters, "prc_policy_parameters: #{missing.join(', ')} is required"
    end

    def validated_prc_policy_value(name, spec, value)
      reject_wrong_prc_policy_type(name, spec, value)
      reject_prc_policy_value_outside_range(name, spec, value)
      reject_prc_policy_value_not_divisible(name, spec, value)
      value
    end

    # ActiveSupport::Duration overrides instance_of? and is_a? and delegates
    # them to the seconds count, so 3.days.instance_of?(Integer) is true.
    # Module#=== is not overridable by the value, so `type === value`
    # rejects ActiveSupport::Duration, true, and Float.
    def prc_policy_type?(value, type)
      type === value
    end

    def reject_wrong_prc_policy_type(name, spec, value)
      type = spec.fetch(:type)
      return if prc_policy_type?(value, type)

      raise InvalidPolicyParameters,
        "prc_policy_parameters: #{name} must be an #{type.name} #{spec.fetch(:unit)}, " \
        "got #{safe_class_name(value)}"
    end

    def reject_prc_policy_value_outside_range(name, spec, value)
      range = spec.fetch(:range)
      return if range.cover?(value)

      raise InvalidPolicyParameters,
        "prc_policy_parameters: #{name} must be between #{range.begin} and #{range.end} inclusive"
    end

    def reject_prc_policy_value_not_divisible(name, spec, value)
      divisor = spec[:divisible_by]
      return if divisor.nil? || (value % divisor).zero?

      raise InvalidPolicyParameters,
        "prc_policy_parameters: #{name} must be #{spec.fetch(:divisible_reason)} (divisible by #{divisor})"
    end

    # Module#===, so the value cannot pretend to be a Hash by overriding
    # #is_a? or #class. A Hash subclass still matches.
    def prc_policy_parameters_hash?(value)
      Hash === value
    end

    # Turns any host-supplied value (a class name, an error message) into
    # a plain String safe to interpolate, bound, and latch, or nil. No
    # method is called on the host object: String === is Module#===, and
    # String.new copies a String subclass into a plain String, so its
    # overrides (#[], #to_s, #encoding, ...) never run. The copy must be
    # in an ASCII-compatible encoding (not UTF-16 or UTF-32, say) and be
    # validly encoded; otherwise nil.
    def safe_host_text(value)
      return nil unless String === value

      copy = String.new(value)
      return nil unless copy.encoding.ascii_compatible? && copy.valid_encoding?

      copy
    rescue StandardError
      nil
    end

    # #class is overridable, and BasicObject does not define it. Bind
    # Kernel's implementation. The class's .name is host-supplied text, so
    # it goes through #safe_host_text and only the plain copy is sliced.
    # If any of that fails, or the name is empty, say "object". Truncate a
    # long class name. Do not inspect-escape it.
    def safe_class_name(object)
      name = safe_host_text(Kernel.instance_method(:class).bind_call(object).name)
      return "object" if name.nil? || name.empty?

      name[0, PRC_POLICY_CLASS_NAME_CHARS]
    rescue StandardError
      "object"
    end

    # Host InvalidPolicyParameters keeps its message when #safe_host_text
    # accepts it. If the message cannot be read, is not a String, is in a
    # non-ASCII-compatible encoding, or is invalidly encoded, name only the
    # error class and do not use the host text. Module#=== decides whether
    # the error is an InvalidPolicyParameters, so an overridden #is_a? is
    # not consulted.
    def prc_policy_parameters_rejection_message(error)
      host_text = (safe_host_text(error.message) if InvalidPolicyParameters === error)
      host_text || prc_policy_parameters_class_name_message(error)
    rescue StandardError
      prc_policy_parameters_class_name_message(error)
    end

    # Bounds the message, latches it, and returns that same text for the
    # setter to raise. Host InvalidPolicyParameters with a long message is
    # re-raised as a new InvalidPolicyParameters (cause nil) rather than the
    # original. If bounding raises a StandardError (a message in a
    # non-ASCII-compatible encoding, say), the fixed unvalidated text is
    # latched and returned instead, so the setter's rescue path still ends
    # in InvalidPolicyParameters with cause nil.
    def record_prc_policy_parameters_rejection(message)
      bounded = begin
        bound_prc_policy_message(message)
      rescue StandardError
        PRC_POLICY_UNVALIDATED_MESSAGE
      end
      @prc_policy_parameters = PrcPolicyParametersRejection.new(bounded)
      bounded
    end

    # Under UNKNOWN_PRC_POLICY_MESSAGE_LIMIT. A longer message keeps its
    # head and ends with "...".
    def bound_prc_policy_message(message)
      text = message.to_s
      max = UNKNOWN_PRC_POLICY_MESSAGE_LIMIT - 1
      return text if text.length <= max

      ellipsis = "..."
      "#{text[0, max - ellipsis.length]}#{ellipsis}"
    end

    # Names the error class only. The setter raises InvalidPolicyParameters
    # with this message and cause: nil, so the original error, whose
    # message may carry host data, is not chained. Total on the rescue
    # path: if building this text raises a StandardError, the fixed
    # PRC_POLICY_UNVALIDATED_MESSAGE is used instead.
    def prc_policy_parameters_class_name_message(error)
      "prc_policy_parameters could not be validated (#{safe_class_name(error)})"
    rescue StandardError
      PRC_POLICY_UNVALIDATED_MESSAGE
    end

    def unknown_prc_policy_keys_detail(unknown)
      sorted = unknown.sort
      names = sorted.first(UNKNOWN_PRC_POLICY_KEYS_NAMED).map { |key|
        bounded_prc_policy_key(key)
      }
      extra = sorted.size - names.size
      detail = "#{unknown_prc_policy_key_noun(sorted)} #{names.join(', ')}"
      extra.positive? ? "#{detail} and #{extra} more" : detail
    end

    def unknown_prc_policy_key_noun(keys)
      keys.one? ? "unknown key" : "unknown keys"
    end

    def bounded_prc_policy_key(key)
      key.to_s[0, UNKNOWN_PRC_POLICY_KEY_CHARS].inspect
    end

    def validated_decision_time_days(value)
      raise ArgumentError, "decision_time_days must be a Hash" unless value.is_a?(Hash)

      freeze_tenant_map(value) { |_tenant, programs|
        raise ArgumentError, "decision_time_days tenant entry must be a Hash" unless programs.is_a?(Hash)

        programs.to_h { |program, days|
          unless days.is_a?(Integer) && days.positive?
            raise ArgumentError, "decision_time_days must be a positive Integer"
          end

          [ stringify_config_key(program), days ]
        }
      }
    end

    def validated_facility_time_zones(value)
      raise ArgumentError, "facility_time_zones must be a Hash" unless value.is_a?(Hash)

      freeze_tenant_map(value) { |_tenant, zones|
        raise ArgumentError, "facility_time_zones tenant entry must be a Hash" unless zones.is_a?(Hash)

        zones.to_h { |facility, zone|
          [ stringify_facility_key(facility), validated_iana_zone(zone) ]
        }
      }
    end

    def freeze_tenant_map(value)
      value.each_with_object({}) { |(tenant, nested), copy|
        copy[stringify_config_key(tenant)] = yield(tenant, nested).freeze
      }.freeze
    end

    def stringify_config_key(key)
      key.to_s.freeze
    end

    def stringify_facility_key(key)
      key.nil? ? nil : stringify_config_key(key)
    end

    def validated_iana_zone(zone)
      raise ArgumentError, "facility time zone must be an IANA zone name" unless zone.is_a?(String)

      TZInfo::Timezone.get(zone)
      zone.frozen? ? zone : zone.dup.freeze
    rescue TZInfo::InvalidTimezoneIdentifier
      raise ArgumentError, "unknown facility time zone: #{zone}"
    end
  end

  class << self
    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield(configuration)
    end

    def reset_configuration!
      @configuration = Configuration.new
    end

    # Convenience accessors
    def adapter
      configuration.adapter
    end

    # A configured gateway, or a fresh default. The default is not memoized:
    # reset_configuration! drops it with the rest of the configuration, and
    # the gateway itself reads Corvid.adapter on each call.
    def vault_text_gateway
      configuration.vault_text_gateway || VaultTextGateway.new
    end

    def edi_adapter
      configuration.edi_adapter
    end

    def sanitize_phi(message)
      configuration.phi_sanitizer.call(message)
    end
  end
end
