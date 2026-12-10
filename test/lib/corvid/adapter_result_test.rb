# frozen_string_literal: true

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

  test "context must be a Hash and is frozen" do
    assert_raises(ArgumentError) do
      Corvid::AdapterResult.new(
        success: true, code: :ok, message: nil, retryable: false, context: []
      )
    end

    result = Corvid::AdapterResult.success(context: { operation: :update_referral })
    assert_raises(FrozenError) { result.context[:extra] = true }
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

  test "from_write returns an AdapterResult argument unchanged" do
    original = Corvid::AdapterResult.success(context: { operation: :update_referral })
    assert_same original, Corvid::AdapterResult.from_write(original, operation: :other_op)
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