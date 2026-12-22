# frozen_string_literal: true

module UsCoreTribalAffiliationCucumberHelpers
  TRIBE_SYSTEM = "https://terminology.example.org/CodeSystem/synthetic-tribe"
  COMMUNITY_SYSTEM = "https://terminology.example.org/CodeSystem/synthetic-community"

  def us_core_tribal_svc
    Corvid::UsCoreTribalAffiliation
  end

  def us_core_tribe_coding(code, display: nil)
    us_core_tribal_svc::Coding.new(
      system: TRIBE_SYSTEM,
      code: code,
      display: display
    )
  end

  def us_core_community_coding(code, display: nil)
    us_core_tribal_svc::Coding.new(
      system: COMMUNITY_SYSTEM,
      code: code,
      display: display
    )
  end

  def us_core_affiliation_record(tribe_code:, community_code: nil, enrolled: true, enrolled_recorded: true)
    enrolled_value = enrolled_recorded ? enrolled : nil
    us_core_tribal_svc::Record.new(
      affiliations: [
        us_core_tribal_svc::Affiliation.new(
          tribe: us_core_tribe_coding(tribe_code, display: "Synthetic Tribe #{tribe_code}"),
          enrolled: enrolled_value
        )
      ],
      community: community_code ? us_core_community_coding(community_code) : nil
    )
  end
end
World(UsCoreTribalAffiliationCucumberHelpers)

Given("a US Core tribal affiliation internal record with tribe {string} and community {string}") do |tribe, community|
  @us_core_tribal_record = us_core_affiliation_record(tribe_code: tribe, community_code: community, enrolled: true)
end

Given("a US Core tribal affiliation internal record with unknown tribe code {string} and community {string}") do |tribe, community|
  @us_core_tribal_record = us_core_affiliation_record(tribe_code: tribe, community_code: community)
end

Given("US Core tribal affiliation code sets recognize {string} as active only") do |community_code|
  @us_core_tribe_code_set = Corvid::TribalAffiliationCodeSet.new(
    system: UsCoreTribalAffiliationCucumberHelpers::TRIBE_SYSTEM,
    version: "cucumber-v2",
    codes: { "SYN-T01" => :active }
  )
  @us_core_community_code_set = Corvid::TribalAffiliationCodeSet.new(
    system: UsCoreTribalAffiliationCucumberHelpers::COMMUNITY_SYSTEM,
    version: "cucumber-v2",
    codes: { community_code => :active }
  )
end

When("Corvid reconciles US Core tribal affiliation against those code sets") do
  @us_core_tribal_reconciliation = us_core_tribal_svc.reconcile(
    @us_core_tribal_record,
    tribe_code_set: @us_core_tribe_code_set,
    community_code_set: @us_core_community_code_set
  )
end

When("Corvid reconciles US Core tribal affiliation with no code sets supplied") do
  @us_core_tribal_reconciliation = us_core_tribal_svc.reconcile(
    @us_core_tribal_record,
    tribe_code_set: nil,
    community_code_set: nil
  )
end

Then("the US Core tribal affiliation tribe code is flagged for reconciliation with status unknown") do
  refute @us_core_tribal_reconciliation.clean?
  flag = @us_core_tribal_reconciliation.flags.find { |f| f.field == :tribe }
  assert flag, "expected a tribe reconciliation flag"
  assert_equal :unknown, flag.status
end

Then("US Core tribal affiliation reconciliation is not clean") do
  refute @us_core_tribal_reconciliation.clean?
end

Then("US Core tribal affiliation reconciliation flags are unverifiable") do
  assert @us_core_tribal_reconciliation.flags.any?, "expected at least one flag"
  assert @us_core_tribal_reconciliation.flags.all? { |f| f.status == :unverifiable }
end
