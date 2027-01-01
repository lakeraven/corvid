# frozen_string_literal: true

require "test_helper"
require "stringio"
require "corvid/adapters/fhir_demo_adapter"
require "corvid/demo/fhir_overlay_data"
require "corvid/demo/fhir_overlay_ingest"

class Corvid::Demo::FhirOverlayIngestPatientIdentifierTest < ActiveSupport::TestCase
  Ingest = Corvid::Demo::FhirOverlayIngest
  Data = Corvid::Demo::FhirOverlayData

  DIGIT_ONLY_REF = "87654"
  NBSP = "\u00A0"
  IDEO_SPACE = "\u3000"
  EXPECTED_INGEST_KEYS = %i[
    cases_created obligations_created skipped skipped_reasons
    patients_claims_unknown patients_unknown
  ].freeze

  def patient_ref(id)
    Corvid::PatientReference.new(
      identifier: id,
      display_name: "TEST,PATIENT #{id}",
      dob: Date.new(1980, 1, 1),
      sex: "F",
      ssn_last4: "0001"
    )
  end

  def claim_line(patient_line_ref, claim_suffix: "digit")
    Corvid::ClaimLineReference.new(
      claim_identifier: "clm_synth_#{claim_suffix}",
      patient_identifier: patient_line_ref,
      provider_identifier: "vend_test_001",
      procedure_code: "99213",
      procedure_display: nil,
      serviced_date: Date.new(2026, 1, 2),
      billed_amount: BigDecimal("100.00"),
      amount_error: nil,
      currency: "USD",
      sequence: 1
    )
  end

  def stub_ingest_adapter(patient_id:, claim_lines:)
    test = self
    Corvid::Adapters::MockAdapter.new.tap do |adapter|
      adapter.define_singleton_method(:find_patient) { |id| test.patient_ref(id) }
      adapter.define_singleton_method(:list_claims) { |_id| claim_lines }
    end
  end

  def capture_logs
    log_io = StringIO.new
    previous_logger = Rails.logger
    Rails.logger = ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new(log_io))
    begin
      yield
      log_io.string
    ensure
      Rails.logger = previous_logger
    end
  end

  def assert_no_literal_in_corvid_prc_obligations(literal)
    Corvid::PrcObligation.find_each do |row|
      row.attributes.each_value do |value|
        next if value.nil?

        refute_includes value.to_s, literal,
                        "expected no #{literal.inspect} in corvid_prc_obligations row #{row.obligation_id}"
      end
    end
  end

  test "ingest persists FHIR patient reference on patient_identifier not patient_dfn" do
    clinic = Data.clinics.first
    adapter = Corvid::Adapters::FhirDemoAdapter.new(resources: clinic.resources)
    Corvid.configure { |c| c.adapter = adapter }
    patient_id = clinic.resources.find { |r| r["resourceType"] == "Patient" }["id"]

    with_tenant(clinic.tenant) do
      Corvid::TenantContext.current_facility_identifier = clinic.facility
      Ingest.ingest(
        facility: clinic.facility,
        patient_identifiers: [ patient_id ],
        adapter: adapter
      )

      obligation = Corvid::PrcObligation.for_facility(clinic.facility).first
      refute_nil obligation
      assert obligation.respond_to?(:patient_identifier), "expected patient_identifier column"
      assert_equal patient_id, obligation.patient_identifier
      refute obligation.has_attribute?(:patient_dfn), "patient_dfn column must be absent"
    end
  end

  test "ingest stores nil patient_identifier when claim line patient reference is digit-only" do
    roster_id = "pt_digit_only_roster_01"
    facility = "fac_digit_only_ingest"
    adapter = stub_ingest_adapter(
      patient_id: roster_id,
      claim_lines: [ claim_line(DIGIT_ONLY_REF) ]
    )

    with_tenant("tnt_digit_only_ingest") do
      Corvid::TenantContext.current_facility_identifier = facility
      counts = Ingest.ingest(
        facility: facility,
        patient_identifiers: [ roster_id ],
        adapter: adapter
      )

      assert_equal 1, counts[:obligations_created]
      obligation = Corvid::PrcObligation.for_facility(facility).first
      refute_nil obligation
      assert_nil obligation.patient_identifier
      assert_no_literal_in_corvid_prc_obligations(DIGIT_ONLY_REF)
    end
  end

  test "ingest stores nil when digit-only reference has surrounding Unicode whitespace" do
    roster_id = "pt_digit_only_ws_01"
    facility = "fac_digit_only_ws_ingest"
    padded_ref = "#{NBSP}#{DIGIT_ONLY_REF}#{IDEO_SPACE}"
    adapter = stub_ingest_adapter(
      patient_id: roster_id,
      claim_lines: [ claim_line(padded_ref, claim_suffix: "digit_ws") ]
    )

    with_tenant("tnt_digit_only_ws_ingest") do
      Corvid::TenantContext.current_facility_identifier = facility
      Ingest.ingest(
        facility: facility,
        patient_identifiers: [ roster_id ],
        adapter: adapter
      )

      obligation = Corvid::PrcObligation.for_facility(facility).first
      assert_nil obligation.patient_identifier
      assert_no_literal_in_corvid_prc_obligations(DIGIT_ONLY_REF)
    end
  end

  test "re-ingest overwrites stale digit-only patient_identifier with nil" do
    roster_id = "pt_digit_reingest_01"
    facility = "fac_digit_reingest"
    claim_id = "clm_synth_reingest_digit"
    obligation_id = "FHIR-#{claim_id}-1"
    adapter = stub_ingest_adapter(
      patient_id: roster_id,
      claim_lines: [ claim_line(DIGIT_ONLY_REF, claim_suffix: "reingest_digit") ]
    )

    with_tenant("tnt_digit_reingest") do
      Corvid::TenantContext.current_facility_identifier = facility
      imported_at = Time.zone.local(2026, 1, 2, 12, 0, 0)
      Corvid::PrcObligation.create!(
        facility_identifier: facility,
        obligation_id: obligation_id,
        patient_identifier: DIGIT_ONLY_REF,
        vendor_id: "vend_test_001",
        procedure_code: "99213",
        service_date: Date.new(2026, 1, 2),
        status: "A",
        billed_amount_cents: 10_000,
        paid_amount_cents: 10_000,
        currency_iso: "USD",
        fiscal_year: 2026,
        source_file: "fhir:#{claim_id}",
        imported_at: imported_at
      )

      Ingest.ingest(
        facility: facility,
        patient_identifiers: [ roster_id ],
        adapter: adapter,
        imported_at: imported_at
      )

      obligation = Corvid::PrcObligation.find_by!(obligation_id: obligation_id)
      assert_nil obligation.patient_identifier
      assert_no_literal_in_corvid_prc_obligations(DIGIT_ONLY_REF)
    end
  end

  test "ingest logs digit_only_patient_references count without the digit value" do
    roster_id = "pt_digit_log_01"
    facility = "fac_digit_log_ingest"
    adapter = stub_ingest_adapter(
      patient_id: roster_id,
      claim_lines: [ claim_line(DIGIT_ONLY_REF, claim_suffix: "digit_log") ]
    )

    with_tenant("tnt_digit_log_ingest") do
      Corvid::TenantContext.current_facility_identifier = facility
      log_text = capture_logs do
        Ingest.ingest(
          facility: facility,
          patient_identifiers: [ roster_id ],
          adapter: adapter
        )
      end

      warn_lines = log_text.lines.grep(/digit_only_patient_references=/)
      assert_equal 1, warn_lines.size, "expected one digit_only summary line, got:\n#{log_text}"
      assert_includes warn_lines.first, "digit_only_patient_references=1"
      refute_includes warn_lines.first, DIGIT_ONLY_REF
    end
  end

  test "ingest omits digit_only_patient_references log line when count is zero" do
    clinic = Data.clinics.first
    adapter = Corvid::Adapters::FhirDemoAdapter.new(resources: clinic.resources)
    patient_id = clinic.resources.find { |r| r["resourceType"] == "Patient" }["id"]

    with_tenant(clinic.tenant) do
      Corvid::TenantContext.current_facility_identifier = clinic.facility
      log_text = capture_logs do
        Ingest.ingest(
          facility: clinic.facility,
          patient_identifiers: [ patient_id ],
          adapter: adapter
        )
      end

      refute_includes log_text, "digit_only_patient_references="
    end
  end

  test "ingest return hash keys unchanged when handling digit-only references" do
    roster_id = "pt_digit_keys_01"
    facility = "fac_digit_keys_ingest"
    adapter = stub_ingest_adapter(
      patient_id: roster_id,
      claim_lines: [ claim_line(DIGIT_ONLY_REF, claim_suffix: "digit_keys") ]
    )

    with_tenant("tnt_digit_keys_ingest") do
      Corvid::TenantContext.current_facility_identifier = facility
      counts = Ingest.ingest(
        facility: facility,
        patient_identifiers: [ roster_id ],
        adapter: adapter
      )

      assert_equal EXPECTED_INGEST_KEYS.sort, counts.keys.sort
    end
  end
end
