# frozen_string_literal: true

require "test_helper"
require_relative "../../support/tribal_affiliation_fixtures"

# Coding, Affiliation and Record value objects (#1212, part of #438).
class Corvid::UsCoreTribalAffiliationValuesTest < ActiveSupport::TestCase
  include TribalAffiliationFixtures

  test "Coding requires non-blank system and code strings and optional display string" do
    assert_raises(ArgumentError) { svc::Coding.new(system: "", code: "SYN-T01") }
    assert_raises(ArgumentError) { svc::Coding.new(system: TRIBE_SYSTEM, code: "") }
    assert_raises(ArgumentError) { svc::Coding.new(system: TRIBE_SYSTEM, code: "SYN-T01", display: 1) }

    coding = svc::Coding.new(system: "  x  ", code: "  y  ", display: nil)
    assert_equal "  x  ", coding.system
    assert_equal "  y  ", coding.code
    assert_nil coding.display
  end

  test "Coding does not rewrite system code or display" do
    coding = svc::Coding.new(system: "AbC", code: "syn-t01", display: " Mixed Case ")
    assert_equal "AbC", coding.system
    assert_equal "syn-t01", coding.code
    assert_equal " Mixed Case ", coding.display
  end

  test "Coding rejects nil or Symbol system and code" do
    assert_raises(ArgumentError) { svc::Coding.new(system: nil, code: "SYN-T01") }
    assert_raises(ArgumentError) { svc::Coding.new(system: TRIBE_SYSTEM, code: nil) }
    assert_raises(ArgumentError) { svc::Coding.new(system: :tribe, code: "SYN-T01") }
    assert_raises(ArgumentError) { svc::Coding.new(system: TRIBE_SYSTEM, code: :syn_t01) }
  end

  test "Affiliation enrolled must be exactly true false or nil" do
    tribe = tribe_coding
    svc::Affiliation.new(tribe: tribe, enrolled: true)
    svc::Affiliation.new(tribe: tribe, enrolled: false)
    svc::Affiliation.new(tribe: tribe, enrolled: nil)

    assert_raises(ArgumentError) { svc::Affiliation.new(tribe: tribe, enrolled: "true") }
    assert_raises(ArgumentError) { svc::Affiliation.new(tribe: tribe, enrolled: 1) }
  end

  test "Affiliation enrolled reads back exactly as given" do
    tribe = tribe_coding
    assert_nil svc::Affiliation.new(tribe: tribe, enrolled: nil).enrolled
    assert_same true, svc::Affiliation.new(tribe: tribe, enrolled: true).enrolled
    assert_same false, svc::Affiliation.new(tribe: tribe, enrolled: false).enrolled
  end

  test "Affiliation requires tribe to be a Coding" do
    assert_raises(ArgumentError) { svc::Affiliation.new(tribe: { system: TRIBE_SYSTEM, code: "SYN-T01" }, enrolled: true) }
  end

  test "Record stores affiliations frozen and allows empty affiliations and nil community" do
    rec = record(affiliations: [], community: nil)
    assert_equal [], rec.affiliations
    assert_nil rec.community
    assert_predicate rec.affiliations, :frozen?

    assert_raises(FrozenError) { rec.affiliations << affiliation }
  end

  test "Record rejects bad affiliations and community types" do
    aff = affiliation
    assert_raises(ArgumentError) { svc::Record.new(affiliations: aff, community: nil) }
    assert_raises(ArgumentError) { svc::Record.new(affiliations: [ aff, { tribe: aff.tribe } ], community: nil) }
    assert_raises(ArgumentError) { svc::Record.new(affiliations: [ aff ], community: { system: COMMUNITY_SYSTEM, code: "SYN-C01" }) }
  end

  test "Coding keeps an empty display String and freezes its copies" do
    system = +"sys"
    coding = svc::Coding.new(system: system, code: "c", display: "")
    assert_equal "", coding.display
    system << "-changed"
    assert_equal "sys", coding.system
    assert_predicate coding.system, :frozen?
  end
end
