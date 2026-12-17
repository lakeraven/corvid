# frozen_string_literal: true

require "test_helper"
require_relative "../../support/fixed_document_extractor"

# corvid#398 review-thread: revalidate referral under ingest lock, run extract
# and corrected vault writes inside the service tenant.
class Corvid::DocumentExtractionReviewThreadTest < ActiveSupport::TestCase
  TENANT = "tnt_398_rt"
  OTHER_TENANT = "tnt_398_rt_other"
  FACILITY = "fac_398_rt"
  OTHER_FACILITY = "fac_398_rt_other"
  STAFF = "staff_398_rt"
  DOC = "doc_398_rt"
  SECRET = "SYNTHETIC_RT_VALUE_398"

  setup { Corvid::TenantContext.reset! }
  teardown { Corvid::TenantContext.reset! }

  def field(name = "invoice_number", value = SECRET)
    Corvid::DocumentExtractor::Field.new(
      field: name, value: value, page: 1, span_start: 0, span_end: 4, confidence: 0.5,
      extractor_version: "ext_398_rt_v1"
    )
  end

  def referral(suffix = "a", facility: FACILITY)
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_398_rt_#{suffix}", facility_identifier: facility)
      Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_398_rt_#{suffix}", facility_identifier: facility)
    end
  end

  class ReferralMutatingExtractor < Corvid::DocumentExtractor::Base
    def initialize(referral_id:, fields:, **update_columns)
      @referral_id = referral_id
      @fields = fields
      @update_columns = update_columns
    end

    def extract(document_token:, document_kind:)
      Corvid::PrcReferral.unscoped.where(id: @referral_id).update_all(@update_columns) if @update_columns.any?
      @fields
    end
  end

  class RecordingTenantExtractor < Corvid::DocumentExtractor::Base
    attr_reader :tenant_during_extract

    def initialize(fields)
      @fields = fields
    end

    def extract(document_token:, document_kind:)
      @tenant_during_extract = Corvid::TenantContext.current_tenant_identifier
      @fields
    end
  end

  class RecordingVault
    attr_reader :stores

    def initialize
      @stores = []
    end

    def store(case_token:, kind:, text:)
      @stores << {
        kind: kind,
        tenant: Corvid::TenantContext.current_tenant_identifier,
        text: text
      }
      "tok_398_rt_#{@stores.size}"
    end
  end

  class ReferralDeletingExtractor < Corvid::DocumentExtractor::Base
    def initialize(referral_id:, fields:)
      @referral_id = referral_id
      @fields = fields
    end

    def extract(document_token:, document_kind:)
      Corvid::PrcReferral.unscoped.where(id: @referral_id).delete_all
      @fields
    end
  end

  def mutating_service(ref, facility: nil, vault: RecordingVault.new, **changes)
    extractor = ReferralMutatingExtractor.new(
      referral_id: ref.id, fields: [ field ], **changes
    )
    Corvid::DocumentExtractionReview.new(
      tenant: TENANT, facility: facility, extractor: extractor, vault: vault
    )
  end

  # A referral change made during extraction is refused before any value is
  # vaulted: no candidate rows and no vault stores.
  def ingest_and_expect_cross_tenant_refusal(svc, ref, vault)
    assert_raises(Corvid::CrossTenantAccessError) do
      svc.ingest(referral: ref, document_kind: "invoice", document_token: DOC)
    end
    assert_equal 0, Corvid::ExtractionCandidate.unscoped.count
    assert_empty vault.stores
  end

  test "ingest raises CrossTenantAccessError when facility changes during extract without service facility" do
    ref = referral
    vault = RecordingVault.new
    ingest_and_expect_cross_tenant_refusal(
      mutating_service(ref, vault: vault, facility_identifier: OTHER_FACILITY), ref, vault
    )
  end

  test "ingest raises CrossTenantAccessError when facility changes during extract with service facility" do
    ref = referral
    vault = RecordingVault.new
    ingest_and_expect_cross_tenant_refusal(
      mutating_service(ref, facility: FACILITY, vault: vault, facility_identifier: OTHER_FACILITY), ref, vault
    )
  end

  test "ingest raises CrossTenantAccessError when case_id changes during extract" do
    ref = referral
    other_case = with_tenant(TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_398_rt_other_case", facility_identifier: FACILITY)
    end
    vault = RecordingVault.new
    ingest_and_expect_cross_tenant_refusal(
      mutating_service(ref, vault: vault, case_id: other_case.id), ref, vault
    )
  end

  test "ingest raises CrossTenantAccessError when tenant_identifier changes during extract" do
    ref = referral
    vault = RecordingVault.new
    ingest_and_expect_cross_tenant_refusal(
      mutating_service(ref, vault: vault, tenant_identifier: OTHER_TENANT), ref, vault
    )
  end

  test "ingest succeeds when the extractor does not mutate the stored referral" do
    ref = referral
    vault = RecordingVault.new
    svc = Corvid::DocumentExtractionReview.new(
      tenant: TENANT, extractor: FixedDocumentExtractor.new([ field ]), vault: vault
    )
    Corvid::TenantContext.reset!
    rows = svc.ingest(referral: ref, document_kind: "invoice", document_token: DOC)
    assert_equal 1, rows.size
    assert_equal 1, Corvid::ExtractionCandidate.unscoped.count
    assert_equal 1, vault.stores.size
  end

  test "referral recheck during ingest is not satisfied from the query cache" do
    ref = referral
    vault = RecordingVault.new
    svc = mutating_service(ref, vault: vault, facility_identifier: OTHER_FACILITY)
    ActiveRecord::Base.cache do
      ingest_and_expect_cross_tenant_refusal(svc, ref, vault)
    end
  end

  test "ingest raises CrossTenantAccessError when the referral row is deleted during extract" do
    ref = referral
    vault = RecordingVault.new
    extractor = ReferralDeletingExtractor.new(referral_id: ref.id, fields: [ field ])
    svc = Corvid::DocumentExtractionReview.new(tenant: TENANT, extractor: extractor, vault: vault)
    ingest_and_expect_cross_tenant_refusal(svc, ref, vault)
    assert_not Corvid::PrcReferral.unscoped.exists?(id: ref.id)
  end

  test "extract runs with the service tenant set and restores nil ambient afterward" do
    ref = referral
    extractor = RecordingTenantExtractor.new([ field ])
    svc = Corvid::DocumentExtractionReview.new(
      tenant: TENANT, extractor: extractor, vault: RecordingVault.new
    )
    assert_nil Corvid::TenantContext.current_tenant_identifier
    svc.ingest(referral: ref, document_kind: "invoice", document_token: DOC)
    assert_equal TENANT, extractor.tenant_during_extract
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  test "corrected value vault store runs inside the service tenant and restores nil ambient" do
    ref = referral
    vault = RecordingVault.new
    svc = Corvid::DocumentExtractionReview.new(
      tenant: TENANT, extractor: FixedDocumentExtractor.new([ field ]), vault: vault
    )
    candidate = svc.ingest(referral: ref, document_kind: "invoice", document_token: DOC).first

    ingest_stores = vault.stores
    assert_equal 1, ingest_stores.size
    assert_equal :extraction_value, ingest_stores.first[:kind]
    assert_equal TENANT, ingest_stores.first[:tenant]

    Corvid::TenantContext.reset!
    assert_nil Corvid::TenantContext.current_tenant_identifier
    svc.correct(candidate, reviewer: STAFF, value: "SYNTHETIC_RT_CORRECTION_398")

    correction_store = vault.stores.last
    assert_equal :extraction_value, correction_store[:kind]
    assert_equal TENANT, correction_store[:tenant]
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end
end
