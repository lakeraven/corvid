# frozen_string_literal: true

require "corvid"
require "corvid/adapters/unsupported_operation"

Given("the claims intake adapter does not implement send_remittance") do
  claims_intake = Corvid::Adapters::Ports::ClaimsIntake
  @claims_intake_probe = Class.new { include claims_intake }.new
end

When("send_remittance is invoked on the claims intake adapter") do
  @inbound_error = nil
  begin
    @claims_intake_probe.send_remittance([])
  rescue Corvid::Adapters::UnsupportedOperation => error
    @inbound_error = error
  end
end

Then('UnsupportedOperation is raised for operation {string}') do |operation|
  assert_kind_of Corvid::Adapters::UnsupportedOperation, @inbound_error
  assert_equal operation.to_sym, @inbound_error.operation
  assert_equal :claims_intake, @inbound_error.port
end
