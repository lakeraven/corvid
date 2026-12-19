# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::IhsCodeSystemsHardeningTest < ActiveSupport::TestCase
  ELIGIBILITY_URL = Corvid::Terminology::IhsCodeSystems::ELIGIBILITY_URL
  BENEFICIARY_URL = Corvid::Terminology::IhsCodeSystems::BENEFICIARY_URL

  def ihs
    Corvid::Terminology::IhsCodeSystems
  end

  test "a result does not share the caller's code string" do
    code = +"C"
    result = ihs.lookup(ELIGIBILITY_URL, code)
    code.replace("Z")

    assert_equal "C", result.code
    assert result.found?
    assert_equal "CHS & Direct", result.display
  end

  test "a result does not share the caller's system string" do
    system = +ELIGIBILITY_URL
    result = ihs.lookup(system, "C")
    system.replace("other")

    assert_equal ELIGIBILITY_URL, result.system
  end

  test "a result and its strings are frozen" do
    result = ihs.lookup(ELIGIBILITY_URL, +"C")
    assert result.frozen?
    assert result.code.frozen?
    assert result.system.frozen?
  end

  test "a result with neither display nor reason is not found" do
    result = Corvid::Terminology::IhsCodeSystems::LookupResult.new(system: ELIGIBILITY_URL, code: "Q")
    refute result.found?
    assert_equal :could_not_determine, result.determination
  end

  test "a result with a blank display is not found" do
    [ "", "  ", nil ].each do |display|
      result = Corvid::Terminology::IhsCodeSystems::LookupResult.new(
        system: ELIGIBILITY_URL, code: "C", display: display
      )
      refute result.found?, display.inspect
      assert_equal :could_not_determine, result.determination
    end
  end

  test "a result does not share the caller's display string" do
    display = +"CHS & Direct"
    result = Corvid::Terminology::IhsCodeSystems::LookupResult.new(
      system: ELIGIBILITY_URL, code: "C", display: display
    )
    display.replace("x")

    assert_equal "CHS & Direct", result.display
    assert result.display.frozen?
  end

  test "a result built with a blank display stays not found when the caller appends to it" do
    display = +""
    result = Corvid::Terminology::IhsCodeSystems::LookupResult.new(
      system: ELIGIBILITY_URL, code: "C", display: display
    )
    display << "x"

    refute result.found?
    assert_equal :could_not_determine, result.determination
  end

  test "register is atomic when a system is already registered" do
    registry = Corvid::Terminology::Registry.new
    registry.register(ihs.code_systems.last)

    error = assert_raises(ArgumentError) { ihs.register(registry) }
    assert_includes error.message, BENEFICIARY_URL
    assert_raises(Corvid::Terminology::ExpansionError) { registry.resolve(ELIGIBILITY_URL) }
  end

  test "register twice raises and leaves the registry as it was" do
    registry = ihs.register(Corvid::Terminology::Registry.new)
    assert_raises(ArgumentError) { ihs.register(registry) }
    assert_equal "CHS & Direct", registry.resolve(ELIGIBILITY_URL).concept("C").display
  end
end
