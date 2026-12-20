# frozen_string_literal: true

# Shared setup for extraction-candidate tests (corvid#398): a synthetic case
# and PRC referral, and a pending candidate built or written for it. Every
# value is a synthetic code. Pass tenant: to build the referral inside that
# tenant; without it the caller's ambient tenant is used.
module ExtractionCandidateHelpers
  CANDIDATE_DEFAULTS = {
    facility_identifier: "fac_398", document_kind: "prc_authorization", document_token: "doc_398_a",
    field: "authorization_number", value_token: "tok_val_398_a", extractor_version: "ext_398_v1",
    status: "pending"
  }.freeze

  def extraction_referral(suffix = "a", facility: "fac_398", tenant: nil)
    build = lambda do
      kase = Corvid::Case.create!(patient_identifier: "pt_398_#{suffix}", facility_identifier: facility)
      Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_398_#{suffix}", facility_identifier: facility)
    end
    tenant ? with_tenant(tenant, &build) : build.call
  end

  def extraction_candidate(referral, **attrs)
    Corvid::ExtractionCandidate.new(CANDIDATE_DEFAULTS.merge(prc_referral: referral).merge(attrs))
  end

  def create_extraction_candidate!(referral, **attrs)
    candidate = extraction_candidate(referral, **attrs)
    candidate.save!
    candidate
  end

  # Column values for insert_all, which skips the model's validations and
  # callbacks so a test can reach the database checks.
  def extraction_candidate_row(referral, tenant:, **overrides)
    CANDIDATE_DEFAULTS.except(:status).merge(
      tenant_identifier: tenant, prc_referral_id: referral.id, status: "pending"
    ).merge(overrides)
  end
end
