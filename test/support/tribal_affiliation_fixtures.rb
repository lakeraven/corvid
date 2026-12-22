# frozen_string_literal: true

# Shared synthetic fixtures for the tribal affiliation tests (#438).
# Codes and systems are synthetic; no real tribe or community appears.
module TribalAffiliationFixtures
  TRIBE_SYSTEM = "https://terminology.example.org/CodeSystem/synthetic-tribe"
  COMMUNITY_SYSTEM = "https://terminology.example.org/CodeSystem/synthetic-community"

  def svc
    Corvid::UsCoreTribalAffiliation
  end

  def tribe_coding(code: "SYN-T01", display: "Synthetic Tribe One")
    svc::Coding.new(system: TRIBE_SYSTEM, code: code, display: display)
  end

  def community_coding(code: "SYN-C01", display: "Synthetic Community One")
    svc::Coding.new(system: COMMUNITY_SYSTEM, code: code, display: display)
  end

  def affiliation(tribe: nil, enrolled: true)
    svc::Affiliation.new(tribe: tribe || tribe_coding, enrolled: enrolled)
  end

  def record(affiliations: nil, community: nil)
    affs = affiliations.nil? ? [ affiliation ] : affiliations
    svc::Record.new(affiliations: affs, community: community)
  end

  def record_with_community
    svc::Record.new(
      affiliations: [ svc::Affiliation.new(tribe: svc::Coding.new(system: TRIBE_SYSTEM, code: "SYN-T01"), enrolled: true) ],
      community: svc::Coding.new(system: COMMUNITY_SYSTEM, code: "SYN-C01")
    )
  end
end
