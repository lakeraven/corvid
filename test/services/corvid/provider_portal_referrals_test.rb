# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# corvid#1274: provider portal referrals scoped to one receiving organisation.
class Corvid::ProviderPortalReferralsTest < ActiveSupport::TestCase
  include CaseReferralBuilders

  TENANT = "tnt_test"
  OTHER_TENANT = "tnt_test_other"
  AMBIENT_TENANT = "tnt_test_ambient"
  FACILITY = "fac_pp_1274"
  USER = "portal.user.1"
  DECLINE_REASON = "Synthetic decline narrative 1274"
  DOC_TOKEN = "dc_synthetic-doc-1274"
  SEEN_ON = Date.new(2027, 1, 20)
  APPOINTMENT_ON = Date.new(2001, 3, 17)
  CLOCK = Time.utc(2027, 2, 1, 12, 0, 0)

  setup do
    Corvid::TenantContext.reset!
    travel_to CLOCK
  end

  teardown do
    travel_back
    Corvid::TenantContext.reset!
  end

  test "list includes only authorized referrals addressed to this organisation" do
    with_tenant(TENANT) do
      org_a = network_provider!("org_a")
      org_b = network_provider!("org_b")
      addressed = authorized_referral!("rf_pp_a1")
      other_org = authorized_referral!("rf_pp_b1")
      unaddressed = authorized_referral!("rf_pp_none")
      draft = authorized_referral!("rf_pp_draft", status: "draft")
      address!(addressed, org_a)
      address!(other_org, org_b)

      views = portal(org_a).list
      ids = views.map(&:referral_identifier)
      assert_equal [ "rf_pp_a1" ], ids.sort
      views.each do |view|
        assert_equal "awaiting_report", view.fulfilment_status
        assert_nil view.response
      end
    end
  end

  test "show and list raise NotFound with the same message for every hidden referral case" do
    with_tenant(TENANT) do
      org_a = network_provider!("org_a")
      org_b = network_provider!("org_b")
      mine = authorized_referral!("rf_pp_mine")
      theirs = authorized_referral!("rf_pp_theirs")
      bare = authorized_referral!("rf_pp_bare")
      not_authorized = authorized_referral!("rf_pp_unauth", status: "submitted")
      address!(mine, org_a)
      address!(theirs, org_b)
      address!(not_authorized, org_a)
      portal_a = portal(org_a)

      messages = []
      [ 9_999_999, theirs.id, bare.id, not_authorized.id ].each do |rid|
        err = assert_raises(Corvid::ProviderPortal::NotFound) { portal_a.show(rid) }
        messages << err.message
      end
      assert_equal 1, messages.uniq.size

      foreign_id = with_tenant(OTHER_TENANT) do
        foreign = authorized_referral!("rf_pp_foreign")
        address!(foreign, network_provider!("org_foreign"), tenant: OTHER_TENANT)
        foreign.id
      end
      err = assert_raises(Corvid::ProviderPortal::NotFound) { portal_a.show(foreign_id) }
      assert_equal messages.first, err.message
    end
  end

  test "record_seen appends receiving_specialist delivered fulfilment report" do
    with_tenant(TENANT) do
      org = network_provider!("org_a")
      referral = authorized_referral!("rf_pp_seen")
      address!(referral, org)
      before = referral.reload.attributes.slice("status", "authorization_number", "updated_at")
      count_before = Corvid::ReferralFulfilmentReport.unscoped.count

      view = portal(org).record_seen(referral.id, on: SEEN_ON)
      assert_equal "delivered", view.fulfilment_status
      assert_equal before, referral.reload.attributes.slice("status", "authorization_number", "updated_at")
      assert_equal count_before + 1, Corvid::ReferralFulfilmentReport.unscoped.count
      report = Corvid::ReferralFulfilment.latest_report(referral)
      assert_equal "receiving_specialist", report.source
      assert_equal "delivered", report.outcome
    end
  end

  test "decline stores reason as token and records not_delivered; later actions refused" do
    with_tenant(TENANT) do
      org = network_provider!("org_a")
      referral = authorized_referral!("rf_pp_decline")
      address!(referral, org)
      svc = portal(org)
      view = svc.decline(referral.id, reason: DECLINE_REASON)
      assert_equal "declined", view.response
      report = Corvid::ReferralFulfilment.latest_report(referral)
      assert_equal "not_delivered", report.outcome
      assert report.detail_token.present?
      refute_includes Corvid::ProviderPortalEvent.where(action: "decline").pluck(:reason_token), DECLINE_REASON

      assert_raises(Corvid::ProviderPortal::Refused) { svc.accept(referral.id) }
      assert_raises(Corvid::ProviderPortal::Refused) { svc.record_seen(referral.id, on: APPOINTMENT_ON) }
    end
  end

  test "accept record_appointment and attach_returned_item write no fulfilment report" do
    with_tenant(TENANT) do
      org = network_provider!("org_a")
      referral = authorized_referral!("rf_pp_no_report")
      address!(referral, org)
      svc = portal(org)
      count_before = Corvid::ReferralFulfilmentReport.unscoped.count

      svc.accept(referral.id)
      svc.record_appointment(referral.id, on: APPOINTMENT_ON)
      svc.attach_returned_item(referral.id, kind: "consult_note", document_token: DOC_TOKEN)
      assert_equal count_before, Corvid::ReferralFulfilmentReport.unscoped.count
    end
  end

  test "second address call and second seen by same organisation are refused" do
    with_tenant(TENANT) do
      org_a = network_provider!("org_a")
      org_b = network_provider!("org_b")
      referral = authorized_referral!("rf_pp_refuse")
      address!(referral, org_a)
      assert_raises(Corvid::ProviderPortal::Refused) do
        address!(referral, org_b)
      end

      svc = portal(org_a)
      svc.record_seen(referral.id, on: SEEN_ON)
      assert_raises(Corvid::ProviderPortal::Refused) { svc.record_seen(referral.id, on: APPOINTMENT_ON) }
    end
  end

  test "list and show write view audit events; actions write one event each" do
    with_tenant(TENANT) do
      org = network_provider!("org_a")
      r1 = authorized_referral!("rf_pp_audit1")
      r2 = authorized_referral!("rf_pp_audit2")
      address!(r1, org)
      address!(r2, org)
      svc = portal(org)

      Corvid::ProviderPortalEvent.delete_all
      svc.list
      assert_equal 2, Corvid::ProviderPortalEvent.where(action: "view").count

      Corvid::ProviderPortalEvent.delete_all
      svc.show(r1.id)
      assert_equal 1, Corvid::ProviderPortalEvent.where(action: "view", prc_referral_id: r1.id).count

      Corvid::ProviderPortalEvent.delete_all
      svc.accept(r1.id)
      assert_equal 1, Corvid::ProviderPortalEvent.where(action: "accept").count
      assert_equal 0, Corvid::ProviderPortalEvent.where(action: "view").count
    end
  end

  test "every portal method under mismatched ambient tenant raises CrossTenantAccessError and writes nothing" do
    referral_id = nil
    svc = with_tenant(TENANT) do
      org = network_provider!("org_cross")
      referral = authorized_referral!("rf_pp_cross")
      address!(referral, org)
      referral_id = referral.id
      portal(org)
    end
    events_before = Corvid::ProviderPortalEvent.unscoped.count
    reports_before = Corvid::ReferralFulfilmentReport.unscoped.count

    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    assert_raises(Corvid::CrossTenantAccessError) { svc.list }
    assert_raises(Corvid::CrossTenantAccessError) { svc.show(referral_id) }
    assert_raises(Corvid::CrossTenantAccessError) { svc.accept(referral_id) }
    assert_raises(Corvid::CrossTenantAccessError) { svc.decline(referral_id, reason: DECLINE_REASON) }
    assert_raises(Corvid::CrossTenantAccessError) { svc.record_appointment(referral_id, on: APPOINTMENT_ON) }
    assert_raises(Corvid::CrossTenantAccessError) { svc.record_seen(referral_id, on: SEEN_ON) }
    assert_raises(Corvid::CrossTenantAccessError) do
      svc.attach_returned_item(referral_id, kind: "consult_note", document_token: DOC_TOKEN)
    end

    assert_equal events_before, Corvid::ProviderPortalEvent.unscoped.count
    assert_equal reports_before, Corvid::ReferralFulfilmentReport.unscoped.count
  end

  test "accept with blank reason raises ArgumentError and writes nothing" do
    with_tenant(TENANT) do
      org = network_provider!("org_a")
      referral = authorized_referral!("rf_pp_accept_reason")
      address!(referral, org)
      events_before = Corvid::ProviderPortalEvent.unscoped.count
      reports_before = Corvid::ReferralFulfilmentReport.unscoped.count
      svc = portal(org)

      assert_raises(ArgumentError) { svc.accept(referral.id, reason: "   ") }

      assert_equal events_before, Corvid::ProviderPortalEvent.unscoped.count
      assert_equal reports_before, Corvid::ReferralFulfilmentReport.unscoped.count
    end
  end

  test "nil tenant raises MissingTenantContextError; ambient mismatch raises CrossTenantAccessError" do
    with_tenant(TENANT) { network_provider!("org_a") }
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::ProviderPortal::Referrals.new(tenant: nil, network_provider_id: 1, user_identifier: USER)
    end
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    assert_raises(Corvid::CrossTenantAccessError) do
      Corvid::ProviderPortal::Referrals.new(tenant: TENANT, network_provider_id: 1, user_identifier: USER)
    end
  end

  test "invalid portal constructor arguments raise ArgumentError" do
    org = with_tenant(TENANT) { network_provider!("org_a") }
    assert_raises(ArgumentError) do
      Corvid::ProviderPortal::Referrals.new(tenant: TENANT, network_provider_id: org.id, user_identifier: "bad id!")
    end
    assert_raises(ArgumentError) do
      Corvid::ProviderPortal::Referrals.new(tenant: TENANT, network_provider_id: "x", user_identifier: USER)
    end
  end

  test "unknown network provider id raises NotFound for list" do
    assert_raises(Corvid::ProviderPortal::NotFound) do
      portal_id(99_999).list
    end
  end

  test "record_seen refuses a date after today" do
    with_tenant(TENANT) do
      org = network_provider!("org_a")
      referral = authorized_referral!("rf_pp_future")
      address!(referral, org)
      assert_raises(ArgumentError) do
        portal(org).record_seen(referral.id, on: Date.new(2027, 2, 2))
      end
    end
  end

  test "attach_returned_item validates kind and document_token" do
    with_tenant(TENANT) do
      org = network_provider!("org_a")
      referral = authorized_referral!("rf_pp_attach")
      address!(referral, org)
      svc = portal(org)
      assert_raises(ArgumentError) { svc.attach_returned_item(referral.id, kind: "raw_note", document_token: DOC_TOKEN) }
      assert_raises(ArgumentError) { svc.attach_returned_item(referral.id, kind: "consult_note", document_token: "not-a-token") }
    end
  end

  test "addressing refuses foreign tenant unsaved or nil referral" do
    with_tenant(TENANT) do
      org = network_provider!("org_a")
      referral = authorized_referral!("rf_pp_addr")
      assert_raises(Corvid::ProviderPortal::NotFound) { address!(referral, org, tenant: OTHER_TENANT) }
      assert_raises(Corvid::ProviderPortal::NotFound) { address!(nil, org) }
      unsaved = Corvid::PrcReferral.new(case: Corvid::Case.new(patient_identifier: "pt_u"))
      assert_raises(Corvid::ProviderPortal::NotFound) { address!(unsaved, org) }
    end
  end

  test "audit failure on record_seen raises and leaves no fulfilment report" do
    with_tenant(TENANT) do
      org = network_provider!("org_a")
      referral = authorized_referral!("rf_pp_audit_fail")
      address!(referral, org)
      count_before = Corvid::ReferralFulfilmentReport.unscoped.count
      svc = portal(org)
      Corvid::ProviderPortalEvent.stub(:create!, ->(*) { raise ActiveRecord::StatementInvalid, "audit down" }) do
        assert_raises(ActiveRecord::StatementInvalid) { svc.record_seen(referral.id, on: SEEN_ON) }
      end
      assert_equal count_before, Corvid::ReferralFulfilmentReport.unscoped.count
    end
  end

  test "decline fulfilment detail is readable via report.detail when vault_text_gateway is injected" do
    with_tenant(TENANT) do
      org = network_provider!("org_vault_gateway_decline")
      referral = authorized_referral!("rf_pp_vault_gateway_decline")
      address!(referral, org)
      reason = "Synthetic injected vault_text_gateway decline narrative 1274"
      previous_gateway = Corvid.configuration.vault_text_gateway
      Corvid.configure do |c|
        c.vault_text_gateway = Corvid::VaultTextGateway.new(adapter: Corvid::Adapters::MockAdapter.new)
      end
      begin
        svc = portal(org)
        svc.decline(referral.id, reason: reason)
        report = Corvid::ReferralFulfilment.latest_report(referral)
        assert_equal reason, report.detail
        reasons = Corvid::ReferralFulfilment.not_delivered_reasons(referral)
        assert_operator reasons.size, :>, 0
      ensure
        Corvid.configure { |c| c.vault_text_gateway = previous_gateway }
      end
    end
  end

  test "decline stores reason through Corvid.adapter; event and report share one token" do
    with_tenant(TENANT) do
      org = network_provider!("org_adapter_decline")
      referral = authorized_referral!("rf_pp_adapter_decline")
      address!(referral, org)
      reason = "Synthetic Corvid.adapter decline narrative 1274"
      with_corvid_adapter(Corvid::Adapters::MockAdapter.new) do
        svc = portal(org)
        svc.decline(referral.id, reason: reason)

        event = Corvid::ProviderPortalEvent.find_by!(prc_referral_id: referral.id, action: "decline")
        report = Corvid::ReferralFulfilment.latest_report(referral)
        assert_equal event.reason_token, report.detail_token
        assert event.reason_token.present?
        assert_equal reason, report.detail
        reasons = Corvid::ReferralFulfilment.not_delivered_reasons(referral)
        assert_operator reasons.size, :>, 0
      end
    end
  end

  test "decline raises StoreError without leaking reason when Corvid.adapter store fails" do
    with_tenant(TENANT) do
      org = network_provider!("org_adapter_store_fail")
      referral = authorized_referral!("rf_pp_adapter_store_fail")
      address!(referral, org)
      reason = "Synthetic vault store failure detail 1274"
      failing_adapter = Class.new(Corvid::Adapters::MockAdapter) do
        define_method(:store_text) { |**| raise StandardError, "vault store fault embeds #{reason}" }
      end.new
      events_before = Corvid::ProviderPortalEvent.where(prc_referral_id: referral.id).count
      reports_before = referral.fulfilment_reports.count

      with_corvid_adapter(failing_adapter) do
        svc = portal(org)
        err = assert_raises(Corvid::VaultTextGateway::StoreError) { svc.decline(referral.id, reason: reason) }
        refute_includes err.message, reason
      end

      assert_equal events_before, Corvid::ProviderPortalEvent.where(prc_referral_id: referral.id).count
      assert_equal reports_before, referral.reload.fulfilment_reports.count
    end
  end

  test "record_seen refuses when staff already reported not delivered" do
    with_tenant(TENANT) do
      org = network_provider!("org_refuse_seen_not_delivered")
      referral = authorized_referral!("rf_pp_refuse_seen_not_delivered")
      address!(referral, org)
      Corvid::ReferralFulfilment.record_external_report!(
        referral, source: "staff", outcome: "not_delivered", reported_at: Time.current
      )
      events_before = Corvid::ProviderPortalEvent.unscoped.count
      reports_before = Corvid::ReferralFulfilmentReport.unscoped.count
      svc = portal(org)

      err = assert_raises(Corvid::ProviderPortal::Refused) { svc.record_seen(referral.id, on: SEEN_ON) }
      assert_match(/already reported not delivered/i, err.message)

      assert_equal events_before, Corvid::ProviderPortalEvent.unscoped.count
      assert_equal reports_before, Corvid::ReferralFulfilmentReport.unscoped.count
    end
  end

  test "NetworkProvider destroy returns false when an addressed referral exists" do
    with_tenant(TENANT) do
      org = network_provider!("org_destroy_block")
      referral = authorized_referral!("rf_pp_destroy_block")
      address!(referral, org)

      assert_equal false, org.destroy
      assert Corvid::NetworkProvider.exists?(org.id)
    end
  end

  test "Refused carries a non-default message for duplicate accept" do
    with_tenant(TENANT) do
      org = network_provider!("org_refuse_accept")
      referral = authorized_referral!("rf_pp_refuse_accept")
      address!(referral, org)
      svc = portal(org)
      svc.accept(referral.id)

      err = assert_raises(Corvid::ProviderPortal::Refused) { svc.accept(referral.id) }
      assert_match(/already accepted/i, err.message)
    end
  end

  test "Refused carries a non-default message after decline" do
    with_tenant(TENANT) do
      org = network_provider!("org_refuse_after_decline")
      referral = authorized_referral!("rf_pp_refuse_after_decline")
      address!(referral, org)
      svc = portal(org)
      svc.decline(referral.id, reason: DECLINE_REASON)

      err = assert_raises(Corvid::ProviderPortal::Refused) { svc.accept(referral.id) }
      assert_match(/already declined/i, err.message)
    end
  end

  test "Refused carries a non-default message for duplicate seen" do
    with_tenant(TENANT) do
      org = network_provider!("org_refuse_seen")
      referral = authorized_referral!("rf_pp_refuse_seen_msg")
      address!(referral, org)
      svc = portal(org)
      svc.record_seen(referral.id, on: SEEN_ON)

      err = assert_raises(Corvid::ProviderPortal::Refused) { svc.record_seen(referral.id, on: APPOINTMENT_ON) }
      assert_match(/already recorded as seen/i, err.message)
    end
  end

  test "Refused carries a non-default message when declining after staff reported delivered" do
    with_tenant(TENANT) do
      org = network_provider!("org_refuse_decline_delivered")
      referral = authorized_referral!("rf_pp_refuse_decline_delivered")
      address!(referral, org)
      Corvid::ReferralFulfilment.record_external_report!(
        referral, source: "staff", outcome: "delivered", reported_at: Time.current
      )
      svc = portal(org)

      err = assert_raises(Corvid::ProviderPortal::Refused) { svc.decline(referral.id, reason: DECLINE_REASON) }
      assert_match(/already reported delivered/i, err.message)
    end
  end

  test "Refused carries a non-default message for second address" do
    with_tenant(TENANT) do
      org_a = network_provider!("org_refuse_addr_a")
      org_b = network_provider!("org_refuse_addr_b")
      referral = authorized_referral!("rf_pp_refuse_addr_msg")
      address!(referral, org_a)

      err = assert_raises(Corvid::ProviderPortal::Refused) { address!(referral, org_b) }
      assert_match(/already addressed/i, err.message)
    end
  end

  test "decline with Unicode-only whitespace reason raises ArgumentError and writes nothing" do
    with_tenant(TENANT) do
      org = network_provider!("org_unicode_decline")
      referral = authorized_referral!("rf_pp_unicode_decline")
      address!(referral, org)
      events_before = Corvid::ProviderPortalEvent.unscoped.count
      reports_before = Corvid::ReferralFulfilmentReport.unscoped.count
      svc = portal(org)

      assert_raises(ArgumentError) { svc.decline(referral.id, reason: "\u00A0\u2003") }

      assert_equal events_before, Corvid::ProviderPortalEvent.unscoped.count
      assert_equal reports_before, Corvid::ReferralFulfilmentReport.unscoped.count
    end
  end

  test "accept with Unicode-only whitespace reason raises ArgumentError and writes nothing" do
    with_tenant(TENANT) do
      org = network_provider!("org_unicode_accept")
      referral = authorized_referral!("rf_pp_unicode_accept")
      address!(referral, org)
      events_before = Corvid::ProviderPortalEvent.unscoped.count
      reports_before = Corvid::ReferralFulfilmentReport.unscoped.count
      svc = portal(org)

      assert_raises(ArgumentError) { svc.accept(referral.id, reason: "\u00A0\u2003") }

      assert_equal events_before, Corvid::ProviderPortalEvent.unscoped.count
      assert_equal reports_before, Corvid::ReferralFulfilmentReport.unscoped.count
    end
  end

  test "attach_returned_item refuses non-document vault token prefixes" do
    with_tenant(TENANT) do
      org = network_provider!("org_attach_prefix")
      referral = authorized_referral!("rf_pp_attach_prefix")
      address!(referral, org)
      svc = portal(org)
      events_before = Corvid::ProviderPortalEvent.unscoped.count

      %w[pt_synthetic-1 pr_synthetic-1 rf_synthetic-1].each do |token|
        err = assert_raises(ArgumentError) do
          svc.attach_returned_item(referral.id, kind: "consult_note", document_token: token)
        end
        assert_match(/document_token/i, err.message)
      end

      assert_equal events_before, Corvid::ProviderPortalEvent.unscoped.count
    end
  end

  test "attach_returned_item accepts only document tokens with dc_ prefix" do
    with_tenant(TENANT) do
      org = network_provider!("org_attach_dc_only")
      referral = authorized_referral!("rf_pp_attach_dc_only")
      address!(referral, org)
      svc = portal(org)
      events_before = Corvid::ProviderPortalEvent.unscoped.count

      %w[rs_synthetic-1 tnt_test].each do |token|
        assert_raises(ArgumentError) do
          svc.attach_returned_item(referral.id, kind: "consult_note", document_token: token)
        end
      end

      assert_equal events_before, Corvid::ProviderPortalEvent.unscoped.count
    end
  end

  test "record_appointment and record_seen reject out-of-range dates" do
    with_tenant(TENANT) do
      org = network_provider!("org_date_range")
      referral = authorized_referral!("rf_pp_date_range")
      address!(referral, org)
      svc = portal(org)
      events_before = Corvid::ProviderPortalEvent.unscoped.count
      reports_before = Corvid::ReferralFulfilmentReport.unscoped.count

      assert_raises(ArgumentError) { svc.record_appointment(referral.id, on: Date.new(9_000_000, 1, 1)) }
      assert_raises(ArgumentError) { svc.record_seen(referral.id, on: Date.new(-4000, 1, 1)) }

      assert_equal events_before, Corvid::ProviderPortalEvent.unscoped.count
      assert_equal reports_before, Corvid::ReferralFulfilmentReport.unscoped.count
    end
  end

  test "attach_returned_item refuses duplicate document_token for same organisation" do
    with_tenant(TENANT) do
      org = network_provider!("org_attach_dup")
      referral = authorized_referral!("rf_pp_attach_dup")
      address!(referral, org)
      svc = portal(org)
      token = "dc_synthetic-dup-attach-1274"
      events_before = Corvid::ProviderPortalEvent.unscoped.count

      svc.attach_returned_item(referral.id, kind: "consult_note", document_token: token)
      assert_equal events_before + 1, Corvid::ProviderPortalEvent.unscoped.count

      assert_raises(Corvid::ProviderPortal::Refused) do
        svc.attach_returned_item(referral.id, kind: "consult_note", document_token: token)
      end
      assert_equal events_before + 1, Corvid::ProviderPortalEvent.unscoped.count
    end
  end

  test "show builds view without instantiating prior view audit events" do
    with_tenant(TENANT) do
      org = network_provider!("org_no_view_load")
      referral = authorized_referral!("rf_pp_no_view_load")
      address!(referral, org)
      svc = portal(org)

      3.times { svc.show(referral.id) }
      view_events_before = Corvid::ProviderPortalEvent.where(prc_referral_id: referral.id, action: "view").count
      assert_equal 3, view_events_before
      refute Corvid::ProviderPortalEvent.where(prc_referral_id: referral.id).where.not(action: "view").exists?,
             "referral has no non-view portal events"

      portal_event_instantiation_count = 0
      callback = lambda do |*, payload|
        if payload[:class_name] == "Corvid::ProviderPortalEvent"
          portal_event_instantiation_count += payload[:record_count]
        end
      end
      ActiveSupport::Notifications.subscribed(callback, "instantiation.active_record") do
        svc.show(referral.id)
      end

      assert_equal 0, portal_event_instantiation_count,
                   "building the view must not load prior view audit rows as Active Record objects"
      assert_equal view_events_before + 1,
                   Corvid::ProviderPortalEvent.where(prc_referral_id: referral.id, action: "view").count
    end
  end

  private

  def network_provider!(practitioner_identifier)
    Corvid::NetworkProvider.create!(practitioner_identifier: practitioner_identifier)
  end

  def authorized_referral!(identifier, **attrs)
    kase = create_case_row(patient_identifier: "pt_pp_#{identifier}", facility_identifier: FACILITY)
    create_prc_referral_row(
      kase: kase,
      referral_identifier: identifier,
      facility_identifier: FACILITY,
      status: "authorized",
      **attrs
    )
  end

  def address!(referral, network_provider, tenant: TENANT)
    Corvid::ProviderPortal::Addressing.address!(
      tenant: tenant,
      referral: referral,
      network_provider: network_provider
    )
  end

  def portal(network_provider)
    Corvid::ProviderPortal::Referrals.new(
      tenant: TENANT,
      network_provider_id: network_provider.id,
      user_identifier: USER
    )
  end

  def portal_id(network_provider_id)
    Corvid::ProviderPortal::Referrals.new(
      tenant: TENANT,
      network_provider_id: network_provider_id,
      user_identifier: USER
    )
  end

  def with_corvid_adapter(adapter)
    previous = Corvid.adapter
    Corvid.configure { |c| c.adapter = adapter }
    yield
  ensure
    Corvid.configure { |c| c.adapter = previous }
  end
end
