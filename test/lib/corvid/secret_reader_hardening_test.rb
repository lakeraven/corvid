# frozen_string_literal: true

require "test_helper"

class Corvid::SecretReaderHardeningTest < ActiveSupport::TestCase
  ENV_VAR = "CORVID_TEST_390_READER_HARDENING_TOKEN"
  ENV_REF = "env:#{ENV_VAR}"
  MALFORMED = "secret unavailable (unsupported or malformed reference)"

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

  test "env name grammar starts with a letter" do
    assert_equal '\Aenv:([A-Z][A-Z0-9_]*)\z', Corvid::SecretReader::Env::ENV_REFERENCE.source
    assert Corvid::SecretReader::Env::ENV_REFERENCE.match?("env:CORVID_TEST_390_READER_HARDENING_TOKEN")
    refute Corvid::SecretReader::Env::ENV_REFERENCE.match?("env:_LEADING")
    refute Corvid::SecretReader::Env::ENV_REFERENCE.match?("env:lower")
    refute Corvid::SecretReader::Env::ENV_REFERENCE.match?("env:fake-secret-value-zz-9999")
  end

  test "a valid unset env ref is echoed" do
    error = assert_raises(Corvid::SecretUnavailableError) { reader.read(ENV_REF) }

    assert_equal "secret unavailable for #{ENV_REF}", error.message
  end

  test "a malformed env ref is not echoed" do
    ref = "env:fake-secret-value-zz-9999"
    error = assert_raises(Corvid::SecretUnavailableError) { reader.read(ref) }

    assert_equal MALFORMED, error.message
    refute_includes error.message, "fake-secret-value-zz-9999"
    refute_includes error.message, ref
  end

  test "an underscore-leading env name is not echoed" do
    error = assert_raises(Corvid::SecretUnavailableError) { reader.read("env:_LEADING") }

    assert_equal MALFORMED, error.message
    refute_includes error.message, "_LEADING"
  end

  test "another scheme is not echoed" do
    ref = "vault:corvid/tnt_example_a/fhir"
    error = assert_raises(Corvid::SecretUnavailableError) { reader.read(ref) }

    assert_equal MALFORMED, error.message
    refute_includes error.message, ref
    refute_includes error.message, "vault"
  end

  test "env:lower is not echoed" do
    error = assert_raises(Corvid::SecretUnavailableError) { reader.read("env:lower") }

    assert_equal MALFORMED, error.message
    refute_includes error.message, "lower"
  end

  private

  def reader
    Corvid::SecretReader::Env.new
  end
end
