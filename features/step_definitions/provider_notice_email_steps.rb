# frozen_string_literal: true

# Steps for features/provider_notice_email.feature (corvid#1275).

PHI_PATIENT_ID = "pt_provider_notice_phi"
PHI_DISPLAY_NAME = "XYZZY_PROV_NOTICE_PAT_SYNTH"
PHI_DOB = Date.new(2001, 3, 17)
PHI_DIAGNOSIS = "XYZZY_PROV_NOTICE_DX_SYNTH"
PHI_SERVICE = "XYZZY_PROV_NOTICE_SVC_SYNTH"
SENDING_PROGRAM = "Synthetic PRC Notice Program"

After("@provider_notice_email") do
  ActionMailer::Base.deliveries.clear
  Corvid.configuration.provider_notice = nil
end

def provider_notice_config(contact_email: "receiving@example.test")
  {
    from: "programs@example.test",
    sending_program: SENDING_PROGRAM,
    contact: ->(_referral) { contact_email },
    link_url: ->(token:, tenant:) { "https://portal.example.test/invitations/#{token}" },
    link_ttl: 7.days
  }
end

def provider_notice_mail_body(mail)
  if mail.multipart?
    mail.text_part&.decoded.to_s
  else
    mail.body.decoded.to_s
  end
end

def provider_notice_extract_link(body)
  body[%r{https://portal\.example\.test/invitations/[A-Za-z0-9_-]+}]
end

def provider_notice_phi_fragments
  [
    PHI_PATIENT_ID,
    PHI_DISPLAY_NAME,
    PHI_DIAGNOSIS,
    PHI_SERVICE,
    PHI_DOB.iso8601,
    "2001-03-17",
    "03/17/2001",
    "March 17, 2001",
    "17-Mar-2001"
  ]
end

def provider_notice_authorize_referral!(referral)
  referral.submit! if referral.may_submit?
  referral.begin_eligibility_review! if referral.may_begin_eligibility_review?
  checklist = referral.eligibility_checklist || referral.create_eligibility_checklist!(
    tenant_identifier: referral.tenant_identifier,
    facility_identifier: referral.facility_identifier
  )
  Corvid::EligibilityChecklist::NON_APPROVAL_ITEMS.each do |item|
    fields = Corvid::EligibilityChecklist::ITEM_FIELDS.fetch(item)
    kwargs = {}
    kwargs[:source] = "provider_notice_fixture" if fields.key?(:source)
    kwargs[:by] = "usr_prov_notice" if fields.key?(:by)
    checklist.verify_item!(item, **kwargs)
  end
  referral.reload
  referral.request_management_approval! if referral.may_request_management_approval?
  referral.pending_approval_by = "usr_mgr_prov_notice"
  referral.approve_management! if referral.may_approve_management?
  exhaust_alternate_resources!(referral)
  referral.verify_alternate_resources! if referral.may_verify_alternate_resources?
  referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
  referral.authorize! if referral.may_authorize?
  referral.reload
end

Given("provider notice email is enabled for tenant {string}") do |tenant|
  @provider_notice_tenant = tenant
  Corvid::TenantContext.current_tenant_identifier = tenant
  ActionMailer::Base.delivery_method = :test
  ActionMailer::Base.perform_deliveries = true
  ActionMailer::Base.deliveries.clear
  Corvid.configure { |c| c.provider_notice = provider_notice_config }
end

Given("a synthetic patient with distinctive clinical data exists for provider notice tests") do
  Corvid.adapter.add_patient(
    PHI_PATIENT_ID,
    display_name: PHI_DISPLAY_NAME,
    dob: PHI_DOB,
    sex: "F",
    ssn_last4: "1234"
  )
  Corvid.adapter.add_condition(
    PHI_PATIENT_ID,
    Corvid::ConditionReference.new(
      code: "B54",
      code_system: "http://example.test/icd",
      display: PHI_DIAGNOSIS,
      clinical_status: "active",
      category: "problem-list-item",
      onset_date: PHI_DOB
    )
  )
end

Given("an authorized PRC referral exists for provider notice delivery") do
  Corvid::TenantContext.with_tenant(@provider_notice_tenant) do
    @case = Corvid::Case.create!(
      patient_identifier: PHI_PATIENT_ID,
      facility_identifier: "fac_provider_notice"
    )
    @referral = Corvid::PrcReferral.create!(
      case: @case,
      referral_identifier: "rf_prov_notice_#{SecureRandom.hex(4)}",
      facility_identifier: "fac_provider_notice"
    )
    Corvid.adapter.add_referral(
      @referral.referral_identifier,
      patient_identifier: PHI_PATIENT_ID,
      status: "pending",
      estimated_cost: 8_500,
      emergent: false,
      urgent: false,
      chs_approval_status: "P",
      service_requested: PHI_SERVICE
    )
    provider_notice_authorize_referral!(@referral)
    assert_equal "authorized", @referral.status
  end
end

When("the provider notice delivery job has run") do
  ActionMailer::Base.deliveries.clear
  Corvid::TenantContext.with_tenant(@provider_notice_tenant) do
    perform_enqueued_jobs only: Corvid::ReferralDeliveryJob
  end
  @provider_notice_mail = ActionMailer::Base.deliveries.last
  assert @provider_notice_mail, "expected a provider notice email to be delivered"
  @provider_notice_body = provider_notice_mail_body(@provider_notice_mail)
end

Then("the provider notice email subject and body contain only program reference and link") do
  assert_equal SENDING_PROGRAM, @provider_notice_mail.subject
  assert_includes @provider_notice_body, SENDING_PROGRAM
  assert_includes @provider_notice_body, @referral.referral_identifier
  assert provider_notice_extract_link(@provider_notice_body), "expected an https invitation link in the email body"
end

Then("the provider notice email contains none of the synthetic patient identifiers") do
  encoded = [ @provider_notice_mail.subject, @provider_notice_body, @provider_notice_mail.encoded ].join("\n")
  provider_notice_phi_fragments.each do |fragment|
    refute_includes encoded, fragment, "patient data fragment #{fragment.inspect} must not appear in the email"
  end
end

Given("a provider notice email was sent to {string}") do |contact_email|
  Corvid.configure { |c| c.provider_notice = provider_notice_config(contact_email: contact_email) }
  ActionMailer::Base.deliveries.clear
  Corvid::TenantContext.with_tenant(@provider_notice_tenant) do
    @provider_notice_delivery = Corvid::ReferralDeliveryPort.deliver!(@referral)
  end
  @provider_notice_mail = ActionMailer::Base.deliveries.last
  assert @provider_notice_mail, "expected provider notice email"
  @provider_notice_contact = contact_email
  @provider_notice_token = provider_notice_extract_link(provider_notice_mail_body(@provider_notice_mail)).split("/").last
end

When("the signed-in contact redeems the provider notice link once") do
  Corvid::TenantContext.with_tenant(@provider_notice_tenant) do
    @provider_notice_redeemed = Corvid::ReferralDeliveryPort.redeem!(
      token: @provider_notice_token,
      email: @provider_notice_contact
    )
  end
end

When("the signed-in contact attempts to redeem the provider notice link again") do
  Corvid::TenantContext.with_tenant(@provider_notice_tenant) do
    begin
      Corvid::ReferralDeliveryPort.redeem!(
        token: @provider_notice_token,
        email: @provider_notice_contact
      )
      @provider_notice_second_redeem_error = nil
    rescue Corvid::ReferralDeliveryPort::Refused => error
      @provider_notice_second_redeem_error = error
    end
  end
end

Then("the second provider notice redemption is refused") do
  assert_kind_of Corvid::ReferralDeliveryPort::Refused, @provider_notice_second_redeem_error
  Corvid::TenantContext.with_tenant(@provider_notice_tenant) do
    delivery = Corvid::ReferralDelivery.find(@provider_notice_redeemed.id)
    refute_nil delivery.used_at
  end
end
