# frozen_string_literal: true

require "test_helper"

class Corvid::SecretReaderTest < ActiveSupport::TestCase
  ENV_VAR = "CORVID_TEST_390_FHIR_TOKEN"
  ENV_REF = "env:#{ENV_VAR}"
  FAKE_VALUE = "fake-secret-value-a-0001"

  setup do
    @previous = ENV[ENV_VAR]
    ENV.delete(ENV_VAR)
  end

  teardown do
    if @previous.nil?
      ENV.delete(ENV_VAR)
    else
      ENV[ENV_VAR] = @previous
    end
  end

  test "base SecretReader#read raises NotImplementedError" do
    reader = Corvid::SecretReader.new
    assert_raises(NotImplementedError) { reader.read(ENV_REF) }
  end

  test "Env reader returns ENV value for a valid env: ref" do
    ENV[ENV_VAR] = FAKE_VALUE
    reader = Corvid::SecretReader::Env.new
    assert_equal FAKE_VALUE, reader.read(ENV_REF)
  end

  test "Env reader raises SecretUnavailableError when variable is unset" do
    reader = Corvid::SecretReader::Env.new
    error = assert_raises(Corvid::SecretUnavailableError) { reader.read(ENV_REF) }
    assert_includes error.message, ENV_REF
    refute_includes error.message, FAKE_VALUE
  end

  test "Env reader raises SecretUnavailableError when variable is empty" do
    ENV[ENV_VAR] = ""
    reader = Corvid::SecretReader::Env.new
    assert_raises(Corvid::SecretUnavailableError) { reader.read(ENV_REF) }
  end

  test "Env reader raises SecretUnavailableError when variable is whitespace only" do
    ENV[ENV_VAR] = "   \t  "
    reader = Corvid::SecretReader::Env.new
    assert_raises(Corvid::SecretUnavailableError) { reader.read(ENV_REF) }
  end

  test "Env reader raises SecretUnavailableError for nil ref" do
    reader = Corvid::SecretReader::Env.new
    assert_raises(Corvid::SecretUnavailableError) { reader.read(nil) }
  end

  test "Env reader raises SecretUnavailableError for blank ref" do
    reader = Corvid::SecretReader::Env.new
    assert_raises(Corvid::SecretUnavailableError) { reader.read("   ") }
  end

  test "Env reader raises SecretUnavailableError for non-env scheme" do
    reader = Corvid::SecretReader::Env.new
    error = assert_raises(Corvid::SecretUnavailableError) do
      reader.read("vault:corvid/tnt_example_a/fhir")
    end
    refute_includes error.message, FAKE_VALUE
  end

  test "Env reader raises SecretUnavailableError for malformed env name env:lower" do
    reader = Corvid::SecretReader::Env.new
    assert_raises(Corvid::SecretUnavailableError) { reader.read("env:lower") }
  end

  test "Env reader raises SecretUnavailableError for malformed ref env:" do
    reader = Corvid::SecretReader::Env.new
    assert_raises(Corvid::SecretUnavailableError) { reader.read("env:") }
  end

  test "Env reader inspect does not reveal a resolved secret value" do
    ENV[ENV_VAR] = FAKE_VALUE
    reader = Corvid::SecretReader::Env.new
    reader.read(ENV_REF)
    inspected = reader.inspect
    refute_includes inspected, FAKE_VALUE
  end
end
