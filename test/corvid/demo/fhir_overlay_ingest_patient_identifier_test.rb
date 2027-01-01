# frozen_string_literal: true

require "test_helper"
require "corvid/adapters/fhir_demo_adapter"
require "corvid/demo/fhir_overlay_data"
require "corvid/demo/fhir_overlay_ingest"

class Corvid::Demo::FhirOverlayIngestPatientIdentifierTest < ActiveSupport::TestCase
  Ingest = Corvid::Demo::FhirOverlayIngest
  Data = Corvid::Demo::FhirOverlayData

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
end
