# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"

# Standalone require of corvid/configuration must resolve Terminology::Registry
# without loading the full engine boot path.
class ConfigurationStandaloneLoadTest < Minitest::Test
  LIB = File.expand_path("../../lib", __dir__)

  def test_configuration_loads_terminology_registry_without_prior_requires
    script = <<~RUBY
      require "corvid/configuration"
      Corvid.configuration
      Corvid.reset_configuration!
      puts Corvid.configuration.terminology_registry.class
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{LIB}", "-e", script)

    assert status.success?, "subprocess failed: #{stderr}"
    assert_equal "Corvid::Terminology::Registry", stdout.strip
  end
end
