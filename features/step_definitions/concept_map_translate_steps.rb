# frozen_string_literal: true

module ConceptMapTranslateSteps
  LOCAL_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-local"
  STD_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-standard"
  FEAT_MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-feature"
end

Given("a tenant {string} for concept map translation") do |tenant|
  @tenant = tenant
  Corvid::TenantContext.current_tenant_identifier = tenant
end

Given("an active synthetic concept map from local to standard codes") do
  @concept_map = Corvid::ConceptMap.create!(
    url: ConceptMapTranslateSteps::FEAT_MAP_URL,
    status: "active",
    source_system: ConceptMapTranslateSteps::LOCAL_SYSTEM,
    target_system: ConceptMapTranslateSteps::STD_SYSTEM
  )
  Corvid::ConceptMapElement.create!(
    concept_map: @concept_map,
    source_code: "LOC-001",
    target_code: "STD-100",
    equivalence: "equivalent"
  )
end

When("I translate concept map code {string} in the local synthetic system forward") do |code|
  @translation = Corvid::ConceptMapTranslation.translate(
    code: code,
    system: ConceptMapTranslateSteps::LOCAL_SYSTEM
  )
end

When("I translate concept map code {string} in system {string} forward") do |code, system|
  @translation = Corvid::ConceptMapTranslation.translate(code: code, system: system)
end

When("I translate the last concept map match code in the standard synthetic system in reverse") do
  match = @translation.matches.first
  refute_nil match, "expected a prior forward translation match"
  @translation = Corvid::ConceptMapTranslation.translate(
    code: match.code,
    system: ConceptMapTranslateSteps::STD_SYSTEM,
    reverse: true
  )
end

Then("the concept map translation result should be {word}") do |expected|
  expected_bool = expected == "true"
  refute_nil @translation
  assert_equal expected_bool, @translation.result
end

Then("the concept map translation outcome should be {word}") do |outcome|
  refute_nil @translation
  assert_equal outcome.to_sym, @translation.outcome
end

Then("the concept map translation match should have equivalence {string}") do |equivalence|
  refute_nil @translation
  refute_empty @translation.matches
  assert_equal equivalence, @translation.matches.first.equivalence
end

Then("the concept map translation match code should be {string}") do |code|
  refute_nil @translation
  refute_empty @translation.matches
  assert_equal code, @translation.matches.first.code
end

Then("the concept map translation should have no matches") do
  refute_nil @translation
  assert_empty @translation.matches
end
