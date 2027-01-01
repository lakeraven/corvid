# frozen_string_literal: true

# corvid#1197: payer gaps-in-care lists and read API.

PAYER_GAP_TENANT = "tnt_payer_gap_feat"
PAYER_GAP_FACILITY = "fac_payer_gap_feat"
PAYER_GAP_MEASURE = "http://example.org/Measure/CMS122|1.0"
PAYER_GAP_RECEIVED_AT = Time.utc(2001, 3, 17, 12, 0, 0)

Given("a list for payer {string} covering 2027 with an open gap for {string}") do |payer, patient|
  Corvid::TenantContext.current_tenant_identifier = PAYER_GAP_TENANT
  Corvid::TenantContext.current_facility_identifier = PAYER_GAP_FACILITY
  @payer_gap_measure = PAYER_GAP_MEASURE
  Corvid::PayerGaps.record!(
    payer_identifier: payer,
    period_start_on: Date.new(2027, 1, 1),
    period_end_on: Date.new(2027, 12, 31),
    received_at: PAYER_GAP_RECEIVED_AT,
    source_kind: "deqm",
    source_version: "v1",
    gaps: [
      {
        measure_identifier: PAYER_GAP_MEASURE,
        member_token: "mbr_feat-01",
        status: "open",
        patient_identifier: patient
      }
    ]
  )
end

Then("gaps for {string} on 2027-03-01 include it as open") do |patient|
  Corvid::TenantContext.current_tenant_identifier = PAYER_GAP_TENANT
  gaps = Corvid::PayerGaps.current_for(patient, on: Date.new(2027, 3, 1))
  matching = gaps.select { |g| g.status == "open" && g.patient_identifier == patient }
  assert matching.any?, "expected an open gap for #{patient}, got #{gaps.map(&:status).inspect}"
  assert(matching.any? { |g| g.measure_identifier == @payer_gap_measure })
end

Given("the 2026 list's gap for {string}") do |patient|
  Corvid::TenantContext.current_tenant_identifier = PAYER_GAP_TENANT
  Corvid::TenantContext.current_facility_identifier = PAYER_GAP_FACILITY
  @payer_gap_patient = patient
  Corvid::PayerGaps.record!(
    payer_identifier: "PAYER-A",
    period_start_on: Date.new(2026, 1, 1),
    period_end_on: Date.new(2026, 12, 31),
    received_at: PAYER_GAP_RECEIVED_AT,
    source_kind: "deqm",
    source_version: "v1",
    gaps: [
      {
        measure_identifier: PAYER_GAP_MEASURE,
        member_token: "mbr_feat-02",
        status: "open",
        patient_identifier: patient
      }
    ]
  )
end

Then("on 2027-03-01 it shows as stale, not open") do
  Corvid::TenantContext.current_tenant_identifier = PAYER_GAP_TENANT
  gaps = Corvid::PayerGaps.current_for(@payer_gap_patient, on: Date.new(2027, 3, 1))
  assert gaps.any? { |g| g.status == "stale" }, "expected a stale gap, got #{gaps.map(&:status).inspect}"
  refute gaps.any? { |g| g.status == "open" },
    "expired-list gap must not read as open"
end

Given("no tenant is set") do
  Corvid::TenantContext.reset!
end

When("a list is recorded") do
  @payer_gap_record_error = nil
  begin
    Corvid::PayerGaps.record!(
      payer_identifier: "PAYER-A",
      period_start_on: Date.new(2027, 1, 1),
      period_end_on: Date.new(2027, 12, 31),
      received_at: PAYER_GAP_RECEIVED_AT,
      source_kind: "deqm",
      source_version: "v1",
      gaps: []
    )
  rescue StandardError => e
    @payer_gap_record_error = e
  end
end

Then("it raises before any write") do
  assert_kind_of Corvid::MissingTenantContextError, @payer_gap_record_error
  assert_equal 0, Corvid::PayerGapList.unscoped.count
  assert_equal 0, Corvid::PayerGap.unscoped.count
end
