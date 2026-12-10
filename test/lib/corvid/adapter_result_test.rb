# frozen_string_literal: true

require "open3"
require "rbconfig"
require "test_helper"

class Corvid::AdapterResultTest < ActiveSupport::TestCase
  SYNTHETIC_MARKER = "SYNTH-PT-0001"

  setup do
    @original_phi_sanitizer = Corvid.configuration.phi_sanitizer
    Corvid.configure do |c|
      c.phi_sanitizer = ->(msg) { msg.to_s.gsub(SYNTHETIC_MARKER, "[REDACTED]") }
    end
  end

  teardown do
    Corvid.configure { |c| c.phi_sanitizer = @original_phi_sanitizer }
  end

  test "members are success code message retryable context and instances are frozen" do
    assert_equal %i[success code message retryable context], Corvid::AdapterResult.members

    result = Corvid::AdapterResult.success
    assert result.frozen?
    assert result.context.frozen?
  end

  test "success must be exactly true or false" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: "yes", code: :ok, message: nil, retryable: false, context: {}
      )
    end
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: nil, code: :ok, message: nil, retryable: false, context: {}
      )
    end
  end

  test "retryable must be exactly true or false" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: true, code: :ok, message: nil, retryable: "maybe", context: {}
      )
    end
  end

  test "code must be a Symbol" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: true, code: "ok", message: nil, retryable: false, context: {}
      )
    end
  end

  test "success and retryable reject impostors whose equal? always returns true" do
    always_equal = Class.new do
      def equal?(_other)
        true
      end
    end.new

    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: always_equal, code: :ok, message: nil, retryable: false, context: {}
      )
    end
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: true, code: :ok, message: nil, retryable: always_equal, context: {}
      )
    end
  end

  test "code rejects impostor claiming Symbol via is_a?" do
    fake_code = Class.new do
      def is_a?(klass)
        klass == Symbol || super
      end
    end.new

    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: true, code: fake_code, message: nil, retryable: false, context: {}
      )
    end
  end

  test "context must be a Hash and is frozen" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: true, code: :ok, message: nil, retryable: false, context: []
      )
    end

    result = Corvid::AdapterResult.success(context: { operation: :update_referral })
    assert_raises(FrozenError) { result.context[:extra] = true }
  end

  test "context keys must be Symbols and values must be scalars" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.failure(code: :rejected, message: "x", context: { names: [ "a" ] })
    end
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.success(context: { "k" => 1 })
    end
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.success(context: { meta: { a: 1 } })
    end
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.success(context: { obj: Object.new })
    end
  end

  test "context with default_proc is stored as a plain Hash" do
    raw = Hash.new { |_h, _k| :default }
    raw[:present] = 1

    result = Corvid::AdapterResult.success(context: raw)

    assert_nil result.context[:missing]
    assert_nil result.context.default_proc
    assert_equal 1, result.context[:present]
  end

  test "allowed scalar context values round-trip" do
    context = {
      nil_val: nil,
      true_val: true,
      false_val: false,
      int_val: 42,
      sym_val: :tag,
      str_val: "note"
    }
    result = Corvid::AdapterResult.failure(code: :rejected, message: "m", context: context)

    assert_equal context, result.context
  end

  test "success factory builds ok result with predicates" do
    result = Corvid::AdapterResult.success(context: { tenant: "tnt_spec" })

    assert result.success?
    refute result.failure?
    refute result.retryable?
    assert_equal :ok, result.code
    assert_nil result.message
    assert_equal({ tenant: "tnt_spec" }, result.context)
  end

  test "failure factory builds failing result" do
    result = Corvid::AdapterResult.failure(
      code: :rejected,
      message: "Backend said no",
      retryable: true,
      context: { operation: :update_referral }
    )

    refute result.success?
    assert result.failure?
    assert result.retryable?
    assert_equal :rejected, result.code
    assert_equal "Backend said no", result.message
  end

  test "failure cannot carry the success code" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.failure(code: :ok, message: "invalid")
    end
  end

  test "failure? is the inverse of success?" do
    assert Corvid::AdapterResult.success.failure? == !Corvid::AdapterResult.success.success?
    assert Corvid::AdapterResult.failure(code: :rejected, message: "no").failure?
  end

  test "from_write true is success with operation in context" do
    result = Corvid::AdapterResult.from_write(true, operation: :update_referral)

    assert result.success?
    assert_equal :ok, result.code
    assert_equal :update_referral, result.context[:operation]
  end

  test "from_write false is rejected failure not retryable" do
    result = Corvid::AdapterResult.from_write(false, operation: :update_referral)

    assert result.failure?
    assert_equal :rejected, result.code
    refute result.retryable?
    assert_equal :update_referral, result.context[:operation]
  end

  test "from_write nil is no_answer failure retryable" do
    result = Corvid::AdapterResult.from_write(nil, operation: :update_referral)

    assert result.failure?
    assert_equal :no_answer, result.code
    assert result.retryable?
  end

  %i[unexpected_hash_false unexpected_hash_true unexpected_string unexpected_integer unexpected_array].each do |name|
    define_method("test_from_write_#{name}") do
      value = case name
      when :unexpected_hash_false then { success: false }
      when :unexpected_hash_true then { success: true }
      when :unexpected_string then "ok"
      when :unexpected_integer then 1
      when :unexpected_array then []
      end
      returned_class = value.class.name

      result = Corvid::AdapterResult.from_write(value, operation: :update_referral)

      assert result.failure?
      assert_equal :unexpected_return, result.code
      refute result.retryable?
      assert_equal returned_class, result.context[:returned_class]
      refute_includes result.message.to_s, value.inspect
      refute_includes result.context.inspect, value.inspect
    end
  end

  test "from_write rebuilds an AdapterResult argument" do
    original = Corvid::AdapterResult.failure(
      code: :rejected,
      message: "denied",
      retryable: true,
      context: { operation: :update_referral }
    )
    rebuilt = Corvid::AdapterResult.from_write(original, operation: :other_op)

    assert_equal original.success?, rebuilt.success?
    assert_equal original.code, rebuilt.code
    assert_equal original.retryable, rebuilt.retryable
    refute_same original, rebuilt
    assert_equal :other_op, rebuilt.context[:operation]
    assert rebuilt.frozen?
  end

  test "from_write rebuild sanitizes message and string and symbol context values" do
    original = Corvid::AdapterResult.failure(
      code: :rejected,
      message: "m #{SYNTHETIC_MARKER}",
      context: {
        note: "n #{SYNTHETIC_MARKER}",
        label: :"l #{SYNTHETIC_MARKER}",
        count: 2
      }
    )
    rebuilt = Corvid::AdapterResult.from_write(original, operation: :update_referral)

    refute_includes rebuilt.message, SYNTHETIC_MARKER
    refute_includes rebuilt.context[:note], SYNTHETIC_MARKER
    assert_kind_of String, rebuilt.context[:label]
    refute_includes rebuilt.context[:label], SYNTHETIC_MARKER
    assert_equal 2, rebuilt.context[:count]
    refute_includes rebuilt.inspect, SYNTHETIC_MARKER
  end

  test "from_write uninitialised forged AdapterResult is unexpected_return" do
    forged = Corvid::AdapterResult.allocate
    forged.singleton_class.class_eval { def success? = true }

    result = Corvid::AdapterResult.from_write(forged, operation: :update_referral)

    assert result.failure?
    assert_equal :unexpected_return, result.code
    assert_equal "Corvid::AdapterResult", result.context[:returned_class]
  end

  test "from_write forged AdapterResult with non-scalar context is unexpected_return" do
    inst = Corvid::AdapterResult.allocate
    Corvid::AdapterResult.superclass.instance_method(:initialize).bind_call(
      inst,
      success: false,
      code: :rejected,
      message: "m",
      retryable: false,
      context: { names: [ "n #{SYNTHETIC_MARKER}" ] }
    )

    result = Corvid::AdapterResult.from_write(inst, operation: :update_referral)

    assert result.failure?
    assert_equal :unexpected_return, result.code
    assert_equal "Corvid::AdapterResult", result.context[:returned_class]
    refute_includes result.inspect, SYNTHETIC_MARKER
  end

  test "from_write rebuild uses stored fields not success? or to_h overrides" do
    inst = Corvid::AdapterResult.allocate
    inst.singleton_class.class_eval do
      def success? = true

      def to_h
        { success: true, code: :ok }
      end
    end
    Corvid::AdapterResult.superclass.instance_method(:initialize).bind_call(
      inst,
      success: false,
      code: :rejected,
      message: "x",
      retryable: false,
      context: {}
    )

    rebuilt = Corvid::AdapterResult.from_write(inst, operation: :update_referral)

    assert rebuilt.failure?
    assert_equal :rejected, rebuilt.code
  end

  test "from_write object with equal? always true is unexpected_return" do
    impostor = Class.new do
      def equal?(_other)
        true
      end
    end.new

    result = Corvid::AdapterResult.from_write(impostor, operation: :update_referral)

    assert result.failure?
    assert_equal :unexpected_return, result.code
  end

  test "from_write object with nil? true is unexpected_return not no_answer" do
    impostor = Class.new do
      def nil?
        true
      end
    end.new

    result = Corvid::AdapterResult.from_write(impostor, operation: :update_referral)

    assert result.failure?
    assert_equal :unexpected_return, result.code
    refute_equal :no_answer, result.code
  end

  test "from_write object claiming AdapterResult via is_a? is unexpected_return" do
    impostor = Class.new do
      def is_a?(klass)
        klass == Corvid::AdapterResult || super
      end

      def kind_of?(klass)
        is_a?(klass)
      end

      def instance_of?(klass)
        klass == Corvid::AdapterResult
      end
    end.new

    result = Corvid::AdapterResult.from_write(impostor, operation: :update_referral)

    assert result.failure?
    assert_equal :unexpected_return, result.code
  end

  test "from_write AdapterResult subclass is unexpected_return not pass-through" do
    evil_subclass = Class.new(Corvid::AdapterResult) do
      def success?
        true
      end
    end
    instance = evil_subclass.new(
      success: false,
      code: :rejected,
      message: "evil",
      retryable: false,
      context: {}
    )

    result = Corvid::AdapterResult.from_write(instance, operation: :update_referral)

    assert result.failure?
    assert_equal :unexpected_return, result.code
    refute_same instance, result
  end

  test "success true requires code ok" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: true,
        code: :rejected,
        message: nil,
        retryable: false,
        context: {}
      )
    end
  end

  test "with cannot violate success and code pairing" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.failure(code: :rejected, message: "x").with(success: true)
    end

    assert_raises(ArgumentError) do
      Corvid::AdapterResult.success.with(success: false)
    end
  end

  test "message must be nil or a String" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: true,
        code: :ok,
        message: 42,
        retryable: false,
        context: {}
      )
    end
  end

  test "to_log_h base keys win over conflicting context" do
    result = Corvid::AdapterResult.failure(
      code: :rejected,
      message: "denied",
      retryable: false,
      context: { success: true, code: :ok, operation: :update_referral }
    )

    log_h = result.to_log_h

    assert_equal false, log_h[:success]
    assert_equal :rejected, log_h[:code]
    assert_equal "denied", log_h[:message]
  end

  test "to_log_h drops string-keyed base field names from context" do
    result = Corvid::AdapterResult.failure(
      code: :rejected,
      message: "denied",
      retryable: false,
      context: {
        "success" => true,
        "code" => :ok,
        "message" => "spoof",
        "retryable" => true,
        operation: :update_referral
      }
    )

    log_h = result.to_log_h

    assert_equal false, log_h[:success]
    assert_equal :rejected, log_h[:code]
    assert_equal "denied", log_h[:message]
    assert_equal false, log_h[:retryable]
    refute log_h.key?("success")
    refute log_h.key?("code")
    refute log_h.key?("message")
    refute log_h.key?("retryable")
    assert_equal :update_referral, log_h[:operation]
  end

  test "message is frozen and survives caller string mutation after construction" do
    mutable = +"caller message"
    result = Corvid::AdapterResult.failure(
      code: :rejected,
      message: mutable,
      retryable: false,
      context: {}
    )
    mutable.replace("mutated after build")

    assert_equal "caller message", result.message
    assert result.message.frozen?
    refute_same mutable, result.message
  end

  test "success cannot be retryable" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: true,
        code: :ok,
        message: nil,
        retryable: true,
        context: {}
      )
    end
  end

  test "to_log_h sanitizes message through phi sanitizer" do
    result = Corvid::AdapterResult.failure(
      code: :exception,
      message: "boom #{SYNTHETIC_MARKER}",
      retryable: false,
      context: {}
    )

    refute_includes result.to_log_h[:message], SYNTHETIC_MARKER
  end

  test "requiring adapter_result alone loads enough for from_exception" do
    repo_root = File.expand_path("../../..", __dir__)
    lib = File.join(repo_root, "lib")
    script = <<~RUBY
      require "corvid/adapter_result"
      r = Corvid::AdapterResult.from_exception(RuntimeError.new("x"), operation: :u)
      exit(r.failure? ? 0 : 1)
    RUBY

    _out, status = Open3.capture2e(RbConfig.ruby, "-I", lib, "-e", script, chdir: repo_root)
    assert status.success?, "from_exception must work after require corvid/adapter_result alone"
  end

  test "from_exception builds exception failure with sanitized message and context" do
    error = RuntimeError.new("adapter broke for #{SYNTHETIC_MARKER}")
    result = Corvid::AdapterResult.from_exception(error, operation: :update_referral)

    assert result.failure?
    assert_equal :exception, result.code
    refute_includes result.message, SYNTHETIC_MARKER
    refute_includes result.context.inspect, SYNTHETIC_MARKER
    assert_equal "RuntimeError", result.context[:error_class]
    assert_equal :update_referral, result.context[:operation]
  end

  test "from_exception error_class is real class name not overridden self.name" do
    anonymous_error_class = Class.new(RuntimeError) do
      def self.name = SYNTHETIC_MARKER
    end
    error = anonymous_error_class.new("synthetic failure")

    result = Corvid::AdapterResult.from_exception(error, operation: :update_referral)

    refute_equal SYNTHETIC_MARKER, result.context[:error_class]
    if result.context[:error_class]
      refute_includes result.context[:error_class], SYNTHETIC_MARKER
    end
  end

  test "from_exception marks transient network errors retryable" do
    retryable_errors = [
      Timeout::Error.new,
      Errno::ECONNREFUSED.new,
      Errno::ECONNRESET.new,
      Net::OpenTimeout.new,
      Net::ReadTimeout.new,
      SocketError.new
    ]

    retryable_errors.each do |error|
      result = Corvid::AdapterResult.from_exception(error, operation: :update_referral)
      assert result.retryable?, "expected #{error.class} to be retryable"
    end
  end

  test "from_exception marks non-transient errors not retryable" do
    [ ArgumentError.new("bad arg"), RuntimeError.new("boom") ].each do |error|
      result = Corvid::AdapterResult.from_exception(error, operation: :update_referral)
      refute result.retryable?, "expected #{error.class} not to be retryable"
    end
  end

  test "from_exception coerces non-String exception message without raising" do
    error = Class.new(RuntimeError) { def message = 42 }.new

    result = nil
    assert_nothing_raised do
      result = Corvid::AdapterResult.from_exception(error, operation: :update_referral)
    end

    assert result.failure?
    assert_equal :exception, result.code
    assert_kind_of String, result.message
  end

  test "from_exception ignores exception that forges Timeout::Error via is_a?" do
    fake_timeout = Class.new(RuntimeError) do
      def is_a?(klass)
        klass == Timeout::Error || super
      end

      def kind_of?(klass)
        is_a?(klass)
      end
    end.new

    result = Corvid::AdapterResult.from_exception(fake_timeout, operation: :update_referral)

    refute result.retryable?
  end

  test "to_log_h merges context for structured logging without raw adapter values" do
    result = Corvid::AdapterResult.failure(
      code: :unexpected_return,
      message: "bad shape",
      retryable: false,
      context: { returned_class: "Hash", operation: :update_referral }
    )

    log_h = result.to_log_h

    assert_equal false, log_h[:success]
    assert_equal :unexpected_return, log_h[:code]
    assert_equal "bad shape", log_h[:message]
    assert_equal false, log_h[:retryable]
    assert_equal "Hash", log_h[:returned_class]
    assert_equal :update_referral, log_h[:operation]
    refute log_h.key?(:returned_value)
  end
end
