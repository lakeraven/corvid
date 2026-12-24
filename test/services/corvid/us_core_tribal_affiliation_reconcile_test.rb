# frozen_string_literal: true

require "test_helper"
require_relative "../../support/tribal_affiliation_fixtures"

# reconcile against TribalAffiliationCodeSet versions (#1212, part of #438).
class Corvid::UsCoreTribalAffiliationReconcileTest < ActiveSupport::TestCase
  include TribalAffiliationFixtures

  test "reconcile requires both keyword arguments" do
    rec = record
    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "1",
      codes: { "SYN-T01" => :active }
    )
    assert_raises(ArgumentError) { svc.reconcile(rec) }
    assert_raises(ArgumentError) { svc.reconcile(rec, tribe_code_set: tribe_set) }
    assert_raises(ArgumentError) { svc.reconcile(rec, community_code_set: tribe_set) }
    assert svc.reconcile(rec, tribe_code_set: nil, community_code_set: nil)
  end

  test "reconcile rejects non-Record and invalid code set types" do
    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "1",
      codes: { "SYN-T01" => :active }
    )
    assert_raises(ArgumentError) { svc.reconcile({ affiliations: [], community: nil }, tribe_code_set: nil, community_code_set: nil) }
    assert_raises(ArgumentError) do
      svc.reconcile(record, tribe_code_set: { "SYN-T01" => :active }, community_code_set: nil)
    end
    assert_raises(ArgumentError) do
      svc.reconcile(record, tribe_code_set: nil, community_code_set: { "SYN-C01" => :active })
    end
    assert svc.reconcile(record, tribe_code_set: tribe_set, community_code_set: nil)
  end

  test "reconcile flags only community unverifiable when tribe active in set and community set nil" do
    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "2026-01",
      codes: { "SYN-T01" => :active }
    )
    rec = record(community: community_coding)

    result = svc.reconcile(rec, tribe_code_set: tribe_set, community_code_set: nil)

    refute result.clean?
    assert_equal 1, result.flags.size
    flag = result.flags.sole
    assert_equal :community, flag.field
    assert_equal :unverifiable, flag.status
    assert_nil flag.code_set_version
  end

  test "reconcile leaves record unchanged and flags non-active tribe and community codes" do
    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "2026-01",
      codes: { "SYN-T01" => :active, "SYN-T02" => :deprecated }
    )
    community_set = Corvid::TribalAffiliationCodeSet.new(
      system: COMMUNITY_SYSTEM,
      version: "2026-01",
      codes: { "SYN-C01" => :active, "SYN-C99" => :deprecated }
    )
    rec = record(
      affiliations: [
        affiliation(tribe: tribe_coding(code: "SYN-T02"), enrolled: true),
        affiliation(tribe: tribe_coding(code: "SYN-T99"), enrolled: false)
      ],
      community: community_coding(code: "SYN-C99")
    )

    result = svc.reconcile(rec, tribe_code_set: tribe_set, community_code_set: community_set)

    assert_same rec, result.record
    refute result.clean?
    assert_equal 3, result.flags.size

    tribe_flags = result.flags.select { |f| f.field == :tribe }
    assert_equal [ 0, 1 ], tribe_flags.map(&:index)
    assert_equal :deprecated, tribe_flags[0].status
    assert_equal :unknown, tribe_flags[1].status
    assert_equal "2026-01", tribe_flags[0].code_set_version

    community_flag = result.flags.find { |f| f.field == :community }
    assert_nil community_flag.index
    assert_equal :deprecated, community_flag.status
  end

  test "reconcile flags unverifiable when code set is nil but coding is present" do
    rec = record(community: community_coding)
    result = svc.reconcile(rec, tribe_code_set: nil, community_code_set: nil)
    refute result.clean?
    assert_equal 2, result.flags.size
    assert result.flags.all? { |f| f.status == :unverifiable }
    assert result.flags.all? { |f| f.code_set_version.nil? }
  end

  test "reconcile clean when no codings to check or all active" do
    empty = record(affiliations: [], community: nil)
    assert_predicate svc.reconcile(empty, tribe_code_set: nil, community_code_set: nil), :clean?

    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "1",
      codes: { "SYN-T01" => :active }
    )
    community_set = Corvid::TribalAffiliationCodeSet.new(
      system: COMMUNITY_SYSTEM,
      version: "1",
      codes: { "SYN-C01" => :active }
    )
    rec = record
    assert_predicate svc.reconcile(rec, tribe_code_set: tribe_set, community_code_set: community_set), :clean?
  end

  test "reconcile flags wrong_system on tribe coding" do
    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "1",
      codes: { "SYN-T01" => :active }
    )
    rec = record(
      affiliations: [
        affiliation(tribe: svc::Coding.new(system: "https://terminology.example.org/CodeSystem/other", code: "SYN-T01"))
      ],
      community: nil
    )
    flag = svc.reconcile(rec, tribe_code_set: tribe_set, community_code_set: nil).flags.sole
    assert_equal :wrong_system, flag.status
  end

  test "reconcile with a community code set passed as the tribe set flags wrong_system" do
    community_set = Corvid::TribalAffiliationCodeSet.new(system: COMMUNITY_SYSTEM, version: "1", codes: { "SYN-C01" => :active })
    flags = svc.reconcile(record_with_community, tribe_code_set: community_set, community_code_set: community_set).flags
    assert_equal [ [ :tribe, 0, :wrong_system ] ], flags.map { |f| [ f.field, f.index, f.status ] }
  end
end
