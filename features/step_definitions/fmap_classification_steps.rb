# frozen_string_literal: true

Given("a tenant {string} with the default FMAP rule set loaded") do |tenant|
  @tenant = tenant
  Corvid::TenantContext.current_tenant_identifier = tenant
  Corvid::FmapRuleLoader.load_defaults!
end

Given("a facility {string} holding a {string} facility authority") do |facility, authority_type|
  @facility_authorities ||= {}
  @facility_authorities[facility] = Corvid::FacilityAuthority.create!(
    facility_identifier: facility,
    authority_type: authority_type,
    air_eligible: true,
    effective_on: Date.new(2020, 1, 1)
  )
end

When("an encounter at {string} with date of service {string} is classified for FMAP") do |facility, dos|
  @determination = Corvid::FmapClassificationService.classify!(
    encounter_identifier: "enc_#{facility}_#{dos}",
    facility_identifier: facility,
    date_of_service: Date.parse(dos),
    jurisdiction: "XA",
    facility_authority: @facility_authorities.fetch(facility),
    aian_verified: true,
    evidence_refs: [ { "supports" => "aian_status", "ref" => "dc_01HK8B7Z9XCQVG3F8N5K0R4MWE" } ]
  )
end

When("an unverified-AIAN encounter at {string} with date of service {string} is classified for FMAP") do |facility, dos|
  @determination = Corvid::FmapClassificationService.classify!(
    encounter_identifier: "enc_#{facility}_#{dos}",
    facility_identifier: facility,
    date_of_service: Date.parse(dos),
    jurisdiction: "XA",
    facility_authority: @facility_authorities.fetch(facility),
    aian_verified: false
  )
end

When("an encounter at {string} with date of service {string} is classified with AIAN asserted but no evidence") do |facility, dos|
  @determination = Corvid::FmapClassificationService.classify!(
    encounter_identifier: "enc_#{facility}_#{dos}",
    facility_identifier: facility,
    date_of_service: Date.parse(dos),
    jurisdiction: "XA",
    facility_authority: @facility_authorities.fetch(facility),
    aian_verified: true,
    evidence_refs: []
  )
end

When("an encounter at {string} with date of service {string} is classified and referenced by claim {string}") do |facility, dos, claim|
  @determination = Corvid::FmapClassificationService.classify!(
    encounter_identifier: "enc_#{facility}_#{dos}",
    facility_identifier: facility,
    date_of_service: Date.parse(dos),
    jurisdiction: "XA",
    facility_authority: @facility_authorities.fetch(facility),
    aian_verified: true,
    evidence_refs: [ { "supports" => "aian_status", "ref" => "dc_01HK8B7Z9XCQVG3F8N5K0R4MWE" } ],
    claim_identifier: claim
  )
end

# Issue #705: a write that names evidence or a claim by anything but an
# opaque token is refused, never stored.
When("an encounter at {string} with date of service {string} is classified with the evidence reference {string}") do |facility, dos, ref|
  @classification_error = nil
  begin
    Corvid::FmapClassificationService.classify!(
      encounter_identifier: "enc_#{facility}_#{dos}",
      facility_identifier: facility,
      date_of_service: Date.parse(dos),
      jurisdiction: "XA",
      facility_authority: @facility_authorities.fetch(facility),
      aian_verified: true,
      evidence_refs: [ { "supports" => "aian_status", "ref" => ref } ]
    )
  rescue ArgumentError => e
    @classification_error = e
  end
end

When("an encounter at {string} with date of service {string} is classified and referenced by the refused claim {string}") do |facility, dos, claim|
  @classification_error = nil
  begin
    Corvid::FmapClassificationService.classify!(
      encounter_identifier: "enc_#{facility}_#{dos}",
      facility_identifier: facility,
      date_of_service: Date.parse(dos),
      jurisdiction: "XA",
      facility_authority: @facility_authorities.fetch(facility),
      aian_verified: true,
      evidence_refs: [ { "supports" => "aian_status", "ref" => "dc_01HK8B7Z9XCQVG3F8N5K0R4MWE" } ],
      claim_identifier: claim
    )
  rescue ActiveRecord::RecordInvalid, ArgumentError => e
    @classification_error = e
  end
end

Then("the classification is refused without repeating {string}") do |value|
  refute_nil @classification_error, "expected the classification to be refused"
  refute_match(/unknown keyword/, @classification_error.message)
  refute_includes @classification_error.message, value
end

Then("no FMAP determination is stored") do
  assert_equal 0, Corvid::FmapDetermination.unscoped.count
end

Then("the FMAP category is {string}") do |category|
  assert_equal category, @determination.category
end

Then("the applied rule citation includes {string}") do |fragment|
  assert @determination.rule_citations.any? { |citation| citation.include?(fragment) },
         "expected citations #{@determination.rule_citations.inspect} to include #{fragment.inspect}"
end

Then("the best available category is {string}") do |category|
  assert_equal category, @determination.best_available_category
end

Then("the missing evidence includes {string}") do |item|
  assert_includes @determination.missing_evidence, item
end

Then("editing the determination is rejected as immutable") do
  @determination.category = "non_medicaid"
  assert_raises(ActiveRecord::RecordInvalid) { @determination.save! }
  @determination.reload
end

Then("superseding it appends a correction linked from the original") do
  correction = @determination.supersede_with!(rule_key: "us-regular")
  assert correction.persisted?
  assert_equal correction.id, @determination.reload.superseded_by_id
  assert_equal "fmap_100_uio", @determination.category
end
