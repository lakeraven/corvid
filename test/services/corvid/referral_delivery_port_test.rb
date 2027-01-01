# frozen_string_literal: true

require "test_helper"
require_relative "../../support/prc_referral_workflow_steps"

module Corvid
  class ReferralDeliveryPortTest < ActiveSupport::TestCase
    include PrcReferralWorkflowSteps
    include ActiveJob::TestHelper
    include ActiveSupport::Testing::TimeHelpers

    self.use_transactional_tests = false

    TENANT = "tnt_pvd_notice"
    FACILITY = "fac_pvd_notice"
    PATIENT = "pt_pvd_notice"

    PHI_PATIENT_ID = "pt_notice_phi_z9k2"
    PHI_DISPLAY_NAME = "XYZZY_NOTICE_PAT_SYNTH"
    PHI_DOB = Date.new(2001, 3, 17)
    PHI_DIAGNOSIS = "XYZZY_NOTICE_DX_MALARIA_SYNTH"
    PHI_SERVICE = "XYZZY_NOTICE_SVC_SYNTH"
    RECEIVING_CONTACT = "receiving@example.test"
    KATE_CONTACT = "kate@example.test"
    KELVIN_LOCAL_CONTACT = "\u212Aate@example.test"
    SENDING_PROGRAM = "Synthetic Tribal PRC Program"

    class RaisingDeliveryMethod
      def initialize(_settings = {})
      end

      def deliver!(_mail)
        raise Net::SMTPFatalError, "synthetic smtp failure"
      end
    end

    class BouncingDuringHandoffDeliveryMethod
      def initialize(_settings = {})
      end

      def deliver!(mail)
        Corvid::ReferralDeliveryPort.record_bounce!(message_id: mail.message_id)
      end
    end

    class DisablingDeliveriesInterceptor
      def self.delivering_email(message)
        message.perform_deliveries = false
      end
    end

    setup do
      @original_delivery_method = ActionMailer::Base.delivery_method
      @original_perform_deliveries = ActionMailer::Base.perform_deliveries
      ActionMailer::Base.delivery_method = :test
      ActionMailer::Base.perform_deliveries = true
      ActionMailer::Base.deliveries.clear
      Corvid.reset_configuration!
      Corvid.configure { |c| c.adapter = Corvid::Adapters::MockAdapter.new }
    end

    teardown do
      ActionMailer::Base.delivery_method = @original_delivery_method
      ActionMailer::Base.perform_deliveries = @original_perform_deliveries
      ActionMailer::Base.deliveries.clear
      clear_enqueued_jobs
      Corvid.reset_configuration!
      clean_corvid_tables!
    end

    test "deliver! returns nil when provider_notice is not configured" do
      with_tenant(TENANT) do
        referral = authorized_referral!
        assert_nil ReferralDeliveryPort.deliver!(referral)
        assert_equal 0, ReferralDelivery.count
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "deliver! raises Refused when referral is not authorized" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = draft_referral!
        assert_raises(ReferralDeliveryPort::Refused) {
          ReferralDeliveryPort.deliver!(referral)
        }
        assert_equal 0, ReferralDelivery.count
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "deliver! raises Refused for unknown channel" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        assert_raises(ReferralDeliveryPort::Refused) {
          ReferralDeliveryPort.deliver!(referral, channel: "sms")
        }
      end
    end

    test "deliver! records sent delivery and sends one text email" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        delivery = ReferralDeliveryPort.deliver!(referral)

        assert_instance_of ReferralDelivery, delivery
        assert_equal "sent", delivery.status
        assert_equal "email", delivery.channel
        assert_equal referral.id, delivery.prc_referral_id
        assert_not_nil delivery.sent_at
        assert_not_nil delivery.expires_at
        assert_not_nil delivery.message_id
        assert_not_nil delivery.token_digest
        assert_not_nil delivery.recipient_digest
        assert_nil delivery.failure_code
        assert_nil delivery.used_at

        assert_equal 1, ActionMailer::Base.deliveries.size
        mail = ActionMailer::Base.deliveries.last
        assert_equal [ RECEIVING_CONTACT ], mail.to
        assert_equal SENDING_PROGRAM, mail.subject
        refute mail.multipart?
        assert_equal "text/plain", mail.mime_type
        refute_empty mail_body_text(mail)
        assert_nil mail.attachments.presence
      end
    end

    test "deliver! idempotent while pending or sent and unexpired" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        first = ReferralDeliveryPort.deliver!(referral)
        assert_equal 1, ActionMailer::Base.deliveries.size

        second = ReferralDeliveryPort.deliver!(referral)
        assert_equal first.id, second.id
        assert_equal 1, ActionMailer::Base.deliveries.size
        assert_equal 1, ReferralDelivery.count
      end
    end

    test "deliver! fails interrupted stale pending older than 15 minutes and sends anew" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        stale = ReferralDelivery.create!(
          prc_referral: referral,
          facility_identifier: referral.facility_identifier,
          channel: "email",
          status: "pending"
        )
        stale.update_column(:created_at, 16.minutes.ago)

        delivery = ReferralDeliveryPort.deliver!(referral)
        assert_equal "sent", delivery.status
        refute_equal stale.id, delivery.id
        assert_equal 2, ReferralDelivery.count

        stale.reload
        assert_equal "failed", stale.status
        assert_equal "interrupted", stale.failure_code
        assert_equal 1, ActionMailer::Base.deliveries.size
      end
    end

    test "deliver! returns young pending delivery unchanged and sends nothing" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        young = ReferralDelivery.create!(
          prc_referral: referral,
          facility_identifier: referral.facility_identifier,
          channel: "email",
          status: "pending"
        )
        young.update_column(:created_at, 5.minutes.ago)

        delivery = ReferralDeliveryPort.deliver!(referral)
        assert_equal young.id, delivery.id
        assert_equal "pending", delivery.status
        assert_equal 1, ReferralDelivery.count
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "deliver! ignores unsaved referral attribute changes and uses persisted row" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        referral.status = "draft"
        referral.medical_priority = 99
        assert referral.changed?

        delivery = ReferralDeliveryPort.deliver!(referral)
        assert_equal "sent", delivery.status
        assert referral.changed?, "unsaved changes must not be saved or discarded"
        assert_equal "draft", referral.status
        assert_equal 99, referral.medical_priority
        assert_equal "authorized", referral.reload.status
        assert_equal 1, ActionMailer::Base.deliveries.size
      end
    end

    test "deliver! raises Refused inside an open application transaction and sends nothing" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        assert_raises(ReferralDeliveryPort::Refused) {
          ActiveRecord::Base.transaction do
            ReferralDeliveryPort.deliver!(referral)
          end
        }
        assert_equal 0, ReferralDelivery.count
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "deliver! raises Refused inside joinable false transaction and sends nothing" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        assert_raises(ReferralDeliveryPort::Refused) {
          ActiveRecord::Base.transaction(joinable: false) do
            ReferralDeliveryPort.deliver!(referral)
          end
        }
        assert_equal 0, ReferralDelivery.count
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "deliver! keeps bounce that arrives during mail handoff" do
      captured_token = nil
      configure_provider_notice!(link_url: ->(token:, tenant:) {
        captured_token = token
        "https://portal.example.test/invitations/#{token}"
      })
      ActionMailer::Base.add_delivery_method :bounce_during_handoff, BouncingDuringHandoffDeliveryMethod
      previous_delivery_method = ActionMailer::Base.delivery_method
      ActionMailer::Base.delivery_method = :bounce_during_handoff
      with_tenant(TENANT) do
        referral = authorized_referral!
        delivery = ReferralDeliveryPort.deliver!(referral)

        assert_equal "bounced", delivery.reload.status
        assert_not_nil delivery.bounced_at
        refute_equal "sent", delivery.status

        assert_raises(ReferralDeliveryPort::Refused) {
          ReferralDeliveryPort.redeem!(token: captured_token, email: RECEIVING_CONTACT)
        }
      end
    ensure
      ActionMailer::Base.delivery_method = previous_delivery_method if defined?(previous_delivery_method)
    end

    test "deliver! sends again after failed bounced or expired delivery" do
      configure_provider_notice!(link_ttl: 1.hour)
      with_tenant(TENANT) do
        referral = authorized_referral!

        failed = ReferralDeliveryPort.deliver!(referral)
        failed.update!(status: "failed", failure_code: "no_contact", sent_at: nil)
        assert_equal 1, ActionMailer::Base.deliveries.size
        retry_after_fail = ReferralDeliveryPort.deliver!(referral)
        assert_equal 2, ReferralDelivery.count
        refute_equal failed.id, retry_after_fail.id
        assert_equal 2, ActionMailer::Base.deliveries.size

        bounced = ReferralDeliveryPort.deliver!(referral)
        bounced.update!(status: "bounced", bounced_at: Time.current)
        retry_after_bounce = ReferralDeliveryPort.deliver!(referral)
        assert_equal 3, ReferralDelivery.count
        refute_equal bounced.id, retry_after_bounce.id
        assert_equal 3, ActionMailer::Base.deliveries.size

        expired = ReferralDeliveryPort.deliver!(referral)
        expired.update!(expires_at: 1.minute.ago)
        travel 2.minutes
        retry_after_expiry = ReferralDeliveryPort.deliver!(referral)
        assert_equal 4, ReferralDelivery.count
        refute_equal expired.id, retry_after_expiry.id
        assert_equal 4, ActionMailer::Base.deliveries.size
        travel_back
      end
    end

    test "deliver! failure_code no_contact when contact resolver is blank" do
      configure_provider_notice!(contact: ->(_referral) { nil })
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized_referral!)
        assert_equal "failed", delivery.status
        assert_equal "no_contact", delivery.failure_code
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "deliver! failure_code invalid_contact for multiple or multiline addresses" do
      [
        "one@example.test, two@example.test",
        "one@example.test\ntwo@example.test",
        "one@example.test\r\ntwo@example.test",
        "group:one@example.test;",
        "one@example.test;two"
      ].each do |bad|
        configure_provider_notice!(contact: ->(_referral) { bad })
        with_tenant(TENANT) do
          delivery = ReferralDeliveryPort.deliver!(authorized_referral!)
          assert_equal "failed", delivery.status
          assert_equal "invalid_contact", delivery.failure_code
        end
        ActionMailer::Base.deliveries.clear
      end
    end

    test "deliver! failure_code contact_lookup_failed when resolver raises" do
      configure_provider_notice!(contact: ->(_referral) { raise StandardError, "resolver offline" })
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized_referral!)
        assert_equal "failed", delivery.status
        assert_equal "contact_lookup_failed", delivery.failure_code
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "deliver! retries after failed contact lookup with one email on second attempt" do
      attempts = 0
      configure_provider_notice!(contact: ->(_referral) {
        attempts += 1
        raise StandardError, "resolver offline" if attempts == 1

        RECEIVING_CONTACT
      })
      with_tenant(TENANT) do
        referral = authorized_referral!
        first = ReferralDeliveryPort.deliver!(referral)
        assert_equal "failed", first.status
        assert_equal "contact_lookup_failed", first.failure_code

        second = ReferralDeliveryPort.deliver!(referral)
        assert_equal "sent", second.status
        assert_equal 2, ReferralDelivery.count
        refute_equal first.id, second.id
        assert_equal 1, ActionMailer::Base.deliveries.size
      end
    end

    test "deliver! failure_code invalid_configuration for missing keys bad ttl or newline program" do
      authorized = nil
      with_tenant(TENANT) { authorized = authorized_referral! }

      base = provider_notice_hash
      %i[from sending_program contact link_url link_ttl].each do |missing|
        Corvid.configure { |c| c.provider_notice = base.except(missing) }
        with_tenant(TENANT) do
          delivery = ReferralDeliveryPort.deliver!(authorized.reload)
          assert_equal "invalid_configuration", delivery.failure_code
        end
      end

      configure_provider_notice!(link_ttl: 0.seconds)
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized.reload)
        assert_equal "invalid_configuration", delivery.failure_code
      end

      configure_provider_notice!(sending_program: "Program\nLine Two")
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized.reload)
        assert_equal "invalid_configuration", delivery.failure_code
      end
    end

    test "deliver! failure_code invalid_link when link_url raises or URL is bad" do
      authorized = nil
      with_tenant(TENANT) { authorized = authorized_referral! }

      configure_provider_notice!(link_url: ->(**) { raise StandardError, "link builder down" })
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized.reload)
        assert_equal "invalid_link", delivery.failure_code
      end

      configure_provider_notice!(link_url: ->(token:, **) { "http://insecure.example.test/#{token}" })
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized.reload)
        assert_equal "invalid_link", delivery.failure_code
      end

      configure_provider_notice!(link_url: ->(**) { "https://portal.example.test/invitations/missing-token" })
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized.reload)
        assert_equal "invalid_link", delivery.failure_code
      end
    end

    test "deliver! failure_code unsafe_reference when referral_identifier is not token-safe" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        referral.update_column(:referral_identifier, "bad identifier!")
        delivery = ReferralDeliveryPort.deliver!(referral.reload)
        assert_equal "unsafe_reference", delivery.failure_code
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "deliver! failure_code deliveries_disabled when ActionMailer perform_deliveries is false" do
      configure_provider_notice!
      ActionMailer::Base.perform_deliveries = false
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized_referral!)
        assert_equal "deliveries_disabled", delivery.failure_code
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "deliver! failure_code deliveries_disabled when host interceptor sets message perform_deliveries false" do
      configure_provider_notice!
      ActionMailer::Base.register_interceptor(DisablingDeliveriesInterceptor)
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized_referral!)
        assert_equal "failed", delivery.status
        assert_equal "deliveries_disabled", delivery.failure_code
        assert_nil delivery.token_digest
        assert_empty ActionMailer::Base.deliveries
      end
    ensure
      ActionMailer::Base.unregister_interceptor(DisablingDeliveriesInterceptor)
    end

    test "deliver! failure_code deliveries_disabled when before_deliver throws abort" do
      configure_provider_notice!
      ProviderNoticeMailer.before_deliver { throw :abort }
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized_referral!)
        assert_equal "failed", delivery.status
        assert_equal "deliveries_disabled", delivery.failure_code
        assert_nil delivery.token_digest
        assert_empty ActionMailer::Base.deliveries
      end
    ensure
      restore_provider_notice_mailer_deliver_callbacks!
    end

    test "deliver! failure_code deliveries_disabled when around_deliver never yields" do
      configure_provider_notice!
      ProviderNoticeMailer.around_deliver do
        # Do not yield; delivery must not reach the mail transport.
      end
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized_referral!)
        assert_equal "failed", delivery.status
        assert_equal "deliveries_disabled", delivery.failure_code
        assert_nil delivery.token_digest
        assert_empty ActionMailer::Base.deliveries
      end
    ensure
      restore_provider_notice_mailer_deliver_callbacks!
    end

    test "deliver! failure_code send_error when building the message raises" do
      configure_provider_notice!
      prior = ActionMailer::Base.default_params
      raising_header = proc { raise StandardError, "synthetic header build failure" }
      ActionMailer::Base.default("X-Corvid-Synthetic-Raise" => raising_header)
      with_tenant(TENANT) do
        assert_nothing_raised do
          delivery = ReferralDeliveryPort.deliver!(authorized_referral!)
          assert_equal "failed", delivery.status
          assert_equal "send_error", delivery.failure_code
        end
        assert_equal 1, ReferralDelivery.count
        refute_equal "pending", ReferralDelivery.last.status
        assert_empty ActionMailer::Base.deliveries
      end
    ensure
      ActionMailer::Base.default_params = prior if defined?(prior)
    end

    test "deliver! failure_code send_error when delivery raises even if raise_delivery_errors is false" do
      configure_provider_notice!
      ActionMailer::Base.add_delivery_method :raising_smtp, RaisingDeliveryMethod
      ActionMailer::Base.delivery_method = :raising_smtp
      previous_raise = ActionMailer::Base.raise_delivery_errors
      ActionMailer::Base.raise_delivery_errors = false
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized_referral!)
        assert_equal "send_error", delivery.failure_code
        assert_equal "failed", delivery.status
      end
    ensure
      ActionMailer::Base.delivery_method = :test
      ActionMailer::Base.raise_delivery_errors = previous_raise if defined?(previous_raise)
    end

    test "deliver! email carries only sending program referral_identifier and https link" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        ReferralDeliveryPort.deliver!(referral)
        mail = ActionMailer::Base.deliveries.last
        body = mail_body_text(mail)
        assert_includes body, SENDING_PROGRAM
        assert_includes body, referral.referral_identifier
        assert_match(%r{https://portal\.example\.test/invitations/[A-Za-z0-9_-]+}, body)
        refute_includes body, RECEIVING_CONTACT
      end
    end

    test "deliver! email and digests never store token or address in clear" do
      configure_provider_notice!
      token = nil
      with_tenant(TENANT) do
        referral = authorized_referral!
        delivery = ReferralDeliveryPort.deliver!(referral)
        mail = ActionMailer::Base.deliveries.last
        body = mail_body_text(mail)
        link = extract_link(body)
        token = link.split("/").last

        refute_equal token, delivery.token_digest
        refute_equal RECEIVING_CONTACT, delivery.recipient_digest
        refute_includes delivery.attributes.values.compact.map(&:to_s).join, token
        refute_includes delivery.attributes.values.compact.map(&:to_s).join, RECEIVING_CONTACT
      end
    end

    test "PHI never appears in encoded provider notice email" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral_with_phi_patient!
        ReferralDeliveryPort.deliver!(referral)
        mail = ActionMailer::Base.deliveries.last
        encoded = mail_encoded_payload(mail)
        phi_forbidden_strings.each do |fragment|
          refute_includes encoded, fragment, "PHI fragment #{fragment.inspect} leaked into mail"
        end
      end
    end

    test "token and address do not appear in deliver.action_mailer notification payloads or job args" do
      configure_provider_notice!
      payloads = []
      subscription = ActiveSupport::Notifications.subscribe("deliver.action_mailer") do |*args|
        payloads << ActiveSupport::Notifications::Event.new(*args).payload
      end

      referral = with_tenant(TENANT) { referral_ready_to_authorize! }

      assert_enqueued_jobs 1, only: ReferralDeliveryJob do
        with_tenant(TENANT) { referral.authorize! }
      end

      job_args_blob = enqueued_jobs.filter_map { |entry|
        next unless entry[:job] == ReferralDeliveryJob

        entry[:args]
      }.flatten.map(&:to_s).join
      refute_includes job_args_blob, RECEIVING_CONTACT
      assert_includes job_args_blob, TENANT
      assert_includes job_args_blob, referral.id.to_s

      with_tenant(TENANT) do
        ReferralDeliveryPort.deliver!(referral.reload)
        mail = ActionMailer::Base.deliveries.last
        token = extract_link(mail_body_text(mail)).split("/").last
        delivery = ReferralDelivery.order(:id).last

        payload_blob = payloads.map(&:inspect).join
        refute_includes payload_blob, token
        refute_includes payload_blob, RECEIVING_CONTACT
        refute_includes job_args_blob, token
        refute_includes delivery.token_digest, token
        refute_includes delivery.recipient_digest, RECEIVING_CONTACT
      end
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription) if subscription
    end

    test "authorize commit enqueues ReferralDeliveryJob when feature is on" do
      configure_provider_notice!
      referral = with_tenant(TENANT) { referral_ready_to_authorize! }

      assert_enqueued_jobs 1, only: ReferralDeliveryJob do
        with_tenant(TENANT) { assert referral.authorize! }
      end

      job = enqueued_jobs.find { |entry| entry[:job] == ReferralDeliveryJob }
      assert_equal [ TENANT, referral.id ], job[:args]
    end

    test "authorize and deliver do not log link token or recipient address" do
      configure_provider_notice!
      log_io = StringIO.new
      previous_logger = ActionMailer::Base.logger
      ActionMailer::Base.logger = Logger.new(log_io, level: Logger::DEBUG)

      referral = with_tenant(TENANT) { referral_ready_to_authorize! }
      with_tenant(TENANT) { referral.authorize! }
      perform_enqueued_jobs only: ReferralDeliveryJob

      mail = ActionMailer::Base.deliveries.last
      token = extract_link(mail_body_text(mail)).split("/").last
      log_text = log_io.string

      refute_includes log_text, token
      refute_includes log_text, RECEIVING_CONTACT
    ensure
      ActionMailer::Base.logger = previous_logger if defined?(previous_logger)
    end

    test "authorize does not enqueue ReferralDeliveryJob when feature is off or transaction rolls back" do
      referral = with_tenant(TENANT) { referral_ready_to_authorize! }

      assert_no_enqueued_jobs only: ReferralDeliveryJob do
        with_tenant(TENANT) { assert referral.authorize! }
      end

      referral2 = with_tenant(TENANT) { referral_ready_to_authorize! }
      assert_no_enqueued_jobs only: ReferralDeliveryJob do
        with_tenant(TENANT) do
          ActiveRecord::Base.transaction do
            referral2.authorize!
            raise ActiveRecord::Rollback
          end
        end
      end
    end

    test "denial deferral and plain status update do not enqueue ReferralDeliveryJob" do
      configure_provider_notice!

      denied = with_tenant(TENANT) { referral_in_eligibility_review! }
      assert_no_enqueued_jobs only: ReferralDeliveryJob do
        with_tenant(TENANT) { denied.mark_denied! }
      end

      deferred = with_tenant(TENANT) { referral_in_priority_assignment_for_deferral! }
      assert_no_enqueued_jobs only: ReferralDeliveryJob do
        with_tenant(TENANT) { deferred.mark_deferred! }
      end

      authorized = with_tenant(TENANT) { authorized_referral! }
      assert_no_enqueued_jobs only: ReferralDeliveryJob do
        with_tenant(TENANT) { authorized.update!(status: "authorized") }
      end
    end

    test "ReferralDeliveryJob perform sends through the port" do
      configure_provider_notice!
      referral = with_tenant(TENANT) { referral_ready_to_authorize! }

      with_tenant(TENANT) { referral.authorize! }
      assert_enqueued_jobs 1, only: ReferralDeliveryJob

      ActionMailer::Base.deliveries.clear
      perform_enqueued_jobs only: ReferralDeliveryJob

      with_tenant(TENANT) do
        delivery = ReferralDelivery.find_by!(prc_referral_id: referral.id)
        assert_equal "sent", delivery.status
        assert_equal 1, ActionMailer::Base.deliveries.size
      end
    end

    test "ReferralDeliveryJob perform_now re-enqueues when port returns young pending and sends nothing" do
      configure_provider_notice!
      referral = with_tenant(TENANT) { authorized_referral! }
      clear_enqueued_jobs

      with_tenant(TENANT) do
        young = ReferralDelivery.create!(
          prc_referral: referral,
          facility_identifier: referral.facility_identifier,
          channel: "email",
          status: "pending"
        )
        young.update_column(:created_at, 5.minutes.ago)
        ActionMailer::Base.deliveries.clear

        freeze_time do
          ReferralDeliveryJob.perform_now(TENANT, referral.id)

          retry_job = enqueued_jobs.find { |entry| entry[:job] == ReferralDeliveryJob }
          assert retry_job, "expected ReferralDeliveryJob retry enqueued"
          assert_equal [ TENANT, referral.id ], retry_job[:args]
          assert retry_job[:at], "expected scheduled wait"
          assert_operator retry_job[:at], :>, (Time.current + 15.minutes).to_f
        end

        assert_empty ActionMailer::Base.deliveries
        assert_equal "pending", young.reload.status
      end
    end

    test "ReferralDeliveryJob re-enqueues on send_error and contact_lookup_failed until five executions" do
      configure_provider_notice!
      referral = with_tenant(TENANT) { authorized_referral! }
      clear_enqueued_jobs

      ActionMailer::Base.add_delivery_method :raising_smtp, RaisingDeliveryMethod
      previous_delivery_method = ActionMailer::Base.delivery_method
      ActionMailer::Base.delivery_method = :raising_smtp
      with_tenant(TENANT) do
        4.times do |index|
          clear_enqueued_jobs
          job = ReferralDeliveryJob.new(TENANT, referral.id)
          job.executions = index
          job.perform_now

          retry_job = enqueued_jobs.find { |entry| entry[:job] == ReferralDeliveryJob }
          assert retry_job, "expected retry after execution #{index + 1}"
          assert_equal [ TENANT, referral.id ], retry_job[:args]
          assert retry_job[:at], "expected scheduled wait after execution #{index + 1}"
          delivery = ReferralDelivery.order(:id).last
          assert_equal "failed", delivery.status
          assert_equal "send_error", delivery.failure_code
        end

        clear_enqueued_jobs
        job = ReferralDeliveryJob.new(TENANT, referral.id)
        job.executions = 4
        job.perform_now
        assert_empty enqueued_jobs.select { |entry| entry[:job] == ReferralDeliveryJob }
      end
    ensure
      ActionMailer::Base.delivery_method = previous_delivery_method if defined?(previous_delivery_method)
    end

    test "ReferralDeliveryJob re-enqueues on contact_lookup_failed until five executions" do
      configure_provider_notice!(contact: ->(_referral) { raise StandardError, "resolver offline" })
      referral = with_tenant(TENANT) { authorized_referral! }
      clear_enqueued_jobs

      with_tenant(TENANT) do
        4.times do |index|
          clear_enqueued_jobs
          job = ReferralDeliveryJob.new(TENANT, referral.id)
          job.executions = index
          job.perform_now

          retry_job = enqueued_jobs.find { |entry| entry[:job] == ReferralDeliveryJob }
          assert retry_job, "expected retry after execution #{index + 1}"
          delivery = ReferralDelivery.order(:id).last
          assert_equal "contact_lookup_failed", delivery.failure_code
        end

        clear_enqueued_jobs
        job = ReferralDeliveryJob.new(TENANT, referral.id)
        job.executions = 4
        job.perform_now
        assert_empty enqueued_jobs.select { |entry| entry[:job] == ReferralDeliveryJob }
      end
    end

    test "ReferralDeliveryJob does not re-enqueue after sent or permanent no_contact failure" do
      configure_provider_notice!
      referral = with_tenant(TENANT) { authorized_referral! }
      clear_enqueued_jobs

      with_tenant(TENANT) do
        ReferralDeliveryJob.perform_now(TENANT, referral.id)
        assert_equal "sent", ReferralDelivery.find_by!(prc_referral_id: referral.id).status
        clear_enqueued_jobs

        ReferralDeliveryJob.perform_now(TENANT, referral.id)
        assert_empty enqueued_jobs.select { |entry| entry[:job] == ReferralDeliveryJob }
      end

      referral2 = with_tenant(TENANT) { authorized_referral! }
      clear_enqueued_jobs
      configure_provider_notice!(contact: ->(_referral) { nil })
      with_tenant(TENANT) do
        ReferralDeliveryJob.perform_now(TENANT, referral2.id)
        delivery = ReferralDelivery.find_by!(prc_referral_id: referral2.id)
        assert_equal "failed", delivery.status
        assert_equal "no_contact", delivery.failure_code
        assert_empty enqueued_jobs.select { |entry| entry[:job] == ReferralDeliveryJob }
      end
    end

    test "ReferralDeliveryJob perform_now records enqueue_failed when retry_job returns false" do
      configure_provider_notice!
      referral = with_tenant(TENANT) { authorized_referral! }
      clear_enqueued_jobs

      with_tenant(TENANT) do
        young = ReferralDelivery.create!(
          prc_referral: referral,
          facility_identifier: referral.facility_identifier,
          channel: "email",
          status: "pending"
        )
        young.update_column(:created_at, 5.minutes.ago)

        job = ReferralDeliveryJob.new(TENANT, referral.id)
        assert_nothing_raised do
          job.stub(:retry_job, ->(*) { false }) { job.perform_now }
        end

        delivery = ReferralDelivery.find_by!(prc_referral_id: referral.id)
        assert_equal "failed", delivery.status
        assert_equal "enqueue_failed", delivery.failure_code
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "ReferralDeliveryJob perform_now records enqueue_failed when retry_job raises NotImplementedError" do
      configure_provider_notice!
      referral = with_tenant(TENANT) { authorized_referral! }
      clear_enqueued_jobs

      with_tenant(TENANT) do
        young = ReferralDelivery.create!(
          prc_referral: referral,
          facility_identifier: referral.facility_identifier,
          channel: "email",
          status: "pending"
        )
        young.update_column(:created_at, 5.minutes.ago)

        job = ReferralDeliveryJob.new(TENANT, referral.id)
        assert_nothing_raised do
          job.stub(:retry_job, ->(*) { raise NotImplementedError, "inline adapter" }) { job.perform_now }
        end

        delivery = ReferralDelivery.find_by!(prc_referral_id: referral.id)
        assert_equal "failed", delivery.status
        assert_equal "enqueue_failed", delivery.failure_code
        assert_empty ActionMailer::Base.deliveries
      end
    end

    test "authorize! succeeds with enqueue_failed delivery when ReferralDeliveryJob perform_later raises" do
      configure_provider_notice!
      referral = with_tenant(TENANT) { referral_ready_to_authorize! }

      with_tenant(TENANT) do
        ReferralDeliveryJob.stub(:perform_later, ->(*) { raise StandardError, "enqueue blew up" }) do
          assert referral.authorize!
        end

        assert_equal "authorized", referral.reload.status
        assert_equal 1, ReferralDelivery.count
        delivery = ReferralDelivery.find_by!(prc_referral_id: referral.id)
        assert_equal "failed", delivery.status
        assert_equal "enqueue_failed", delivery.failure_code
      end
    end

    test "deliver! records send_error when host ActionMailer rescues delivery errors" do
      configure_provider_notice!
      original_handlers = ActionMailer::Base.rescue_handlers
      ActionMailer::Base.rescue_from(StandardError) { }
      ActionMailer::Base.add_delivery_method :raising_smtp, RaisingDeliveryMethod
      previous_delivery_method = ActionMailer::Base.delivery_method
      ActionMailer::Base.delivery_method = :raising_smtp
      with_tenant(TENANT) do
        delivery = ReferralDeliveryPort.deliver!(authorized_referral!)
        assert_equal "failed", delivery.status
        assert_equal "send_error", delivery.failure_code
      end
    ensure
      ActionMailer::Base.rescue_handlers = original_handlers if defined?(original_handlers)
      ActionMailer::Base.delivery_method = previous_delivery_method if defined?(previous_delivery_method)
    end

    test "deliver! sent notice omits host ActionMailer default cc bcc and reply_to" do
      configure_provider_notice!
      prior = ActionMailer::Base.default_params
      ActionMailer::Base.default(
        cc: "cc@example.test",
        bcc: "bcc@example.test",
        reply_to: "reply@example.test"
      )
      with_tenant(TENANT) do
        ReferralDeliveryPort.deliver!(authorized_referral!)
        mail = ActionMailer::Base.deliveries.last
        assert_nil mail.cc.presence
        assert_nil mail.bcc.presence
        assert_nil mail.reply_to.presence
      end
    ensure
      ActionMailer::Base.default_params = prior
    end

    test "redeem! marks used_at and returns delivery for matching sent link" do
      configure_provider_notice!
      token = nil
      delivery_id = nil
      with_tenant(TENANT) do
        referral = authorized_referral!
        delivery = ReferralDeliveryPort.deliver!(referral)
        delivery_id = delivery.id
        mail = ActionMailer::Base.deliveries.last
        token = extract_link(mail_body_text(mail)).split("/").last

        redeemed = ReferralDeliveryPort.redeem!(token: token, email: "  #{RECEIVING_CONTACT.upcase}  ")
        assert_equal delivery_id, redeemed.id
        assert_not_nil redeemed.reload.used_at
      end
    end

    test "redeem! raises Refused with one message for every refusal cause" do
      configure_provider_notice!(link_ttl: 30.minutes)
      messages = []
      token_for_tenant = nil

      with_tenant(TENANT) do
        referral = authorized_referral!
        ReferralDeliveryPort.deliver!(referral)
        token_for_tenant = extract_link(mail_body_text(ActionMailer::Base.deliveries.last)).split("/").last

        messages << refused_message { ReferralDeliveryPort.redeem!(token: "", email: RECEIVING_CONTACT) }
        messages << refused_message { ReferralDeliveryPort.redeem!(token: "unknown-token", email: RECEIVING_CONTACT) }
        messages << refused_message { ReferralDeliveryPort.redeem!(token: token_for_tenant, email: "") }

        ReferralDeliveryPort.redeem!(token: token_for_tenant, email: RECEIVING_CONTACT)
        messages << refused_message { ReferralDeliveryPort.redeem!(token: token_for_tenant, email: RECEIVING_CONTACT) }

        referral2 = authorized_referral!
        ReferralDeliveryPort.deliver!(referral2)
        expired_token = extract_link(mail_body_text(ActionMailer::Base.deliveries.last)).split("/").last
        travel 31.minutes
        messages << refused_message { ReferralDeliveryPort.redeem!(token: expired_token, email: RECEIVING_CONTACT) }
        travel_back

        referral3 = authorized_referral!
        delivery3 = ReferralDeliveryPort.deliver!(referral3)
        bounce_token = extract_link(mail_body_text(ActionMailer::Base.deliveries.last)).split("/").last
        ReferralDeliveryPort.record_bounce!(message_id: delivery3.message_id)
        messages << refused_message { ReferralDeliveryPort.redeem!(token: bounce_token, email: RECEIVING_CONTACT) }

        referral4 = authorized_referral!
        ReferralDeliveryPort.deliver!(referral4)
        denied_token = extract_link(mail_body_text(ActionMailer::Base.deliveries.last)).split("/").last
        referral4.update_column(:status, "denied")
        messages << refused_message { ReferralDeliveryPort.redeem!(token: denied_token, email: RECEIVING_CONTACT) }
      end

      with_tenant("tnt_other_notice") do
        messages << refused_message {
          ReferralDeliveryPort.redeem!(token: token_for_tenant, email: RECEIVING_CONTACT)
        }
      end

      assert_equal 1, messages.uniq.size, "expected identical Refused messages, got: #{messages.inspect}"
    end

    test "redeem! refuses kelvin-sign local part that only matches after Unicode case folding" do
      configure_provider_notice!(contact: ->(_referral) { KATE_CONTACT })
      with_tenant(TENANT) do
        referral = authorized_referral!
        ReferralDeliveryPort.deliver!(referral)
        token = extract_link(mail_body_text(ActionMailer::Base.deliveries.last)).split("/").last
        delivery = ReferralDelivery.find_by!(prc_referral_id: referral.id, status: "sent")

        assert_raises(ReferralDeliveryPort::Refused) {
          ReferralDeliveryPort.redeem!(token: token, email: KELVIN_LOCAL_CONTACT)
        }
        assert_nil delivery.reload.used_at
      end
    end

    test "wrong redeem address does not consume the link" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        ReferralDeliveryPort.deliver!(referral)
        token = extract_link(mail_body_text(ActionMailer::Base.deliveries.last)).split("/").last

        assert_raises(ReferralDeliveryPort::Refused) {
          ReferralDeliveryPort.redeem!(token: token, email: "wrong@example.test")
        }

        delivery = ReferralDelivery.find_by!(prc_referral_id: referral.id, status: "sent")
        assert_nil delivery.used_at

        assert ReferralDeliveryPort.redeem!(token: token, email: RECEIVING_CONTACT)
        assert_not_nil delivery.reload.used_at
      end
    end

    test "record_bounce! marks sent delivery bounced and blocks redeem" do
      configure_provider_notice!
      with_tenant(TENANT) do
        referral = authorized_referral!
        delivery = ReferralDeliveryPort.deliver!(referral)
        token = extract_link(mail_body_text(ActionMailer::Base.deliveries.last)).split("/").last

        bounced = ReferralDeliveryPort.record_bounce!(message_id: delivery.message_id)
        assert_equal "bounced", bounced.status
        assert_not_nil bounced.bounced_at

        assert_raises(ReferralDeliveryPort::Refused) {
          ReferralDeliveryPort.redeem!(token: token, email: RECEIVING_CONTACT)
        }
      end
    end

    test "record_bounce! returns nil for unknown message id" do
      configure_provider_notice!
      with_tenant(TENANT) do
        assert_nil ReferralDeliveryPort.record_bounce!(message_id: "unknown-message-id")
      end
    end

    private

    def provider_notice_hash
      {
        from: "programs@example.test",
        sending_program: SENDING_PROGRAM,
        contact: ->(_referral) { RECEIVING_CONTACT },
        link_url: ->(token:, tenant:) { "https://portal.example.test/invitations/#{token}" },
        link_ttl: 7.days
      }
    end

    def configure_provider_notice!(**overrides)
      Corvid.configure { |c| c.provider_notice = provider_notice_hash.merge(overrides) }
    end

    def authorized_referral!
      referral = referral_in_priority_assignment_for_deferral!
      exhaust_alternate_resources!(referral)
      referral.authorize! if referral.may_authorize?
      assert_equal "authorized", referral.reload.status
      seed_adapter(referral)
      referral
    end

    def authorized_referral_with_phi_patient!
      Corvid.adapter.add_patient(
        PHI_PATIENT_ID,
        display_name: PHI_DISPLAY_NAME,
        dob: PHI_DOB,
        sex: "F",
        ssn_last4: "9999"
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
      kase = Corvid::Case.create!(patient_identifier: PHI_PATIENT_ID, facility_identifier: FACILITY)
      referral = Corvid::PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_phi_notice_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: "authorized"
      )
      Corvid.adapter.add_referral(
        referral.referral_identifier,
        patient_identifier: PHI_PATIENT_ID,
        status: "authorized",
        estimated_cost: 12_000,
        emergent: false,
        urgent: false,
        chs_approval_status: "A",
        service_requested: PHI_SERVICE
      )
      referral
    end

    def referral_in_priority_assignment_for_deferral!
      referral = referral_in_eligibility_review!
      complete_checklist_and_management!(referral)
      exhaust_alternate_resources!(referral)
      referral.verify_alternate_resources!
      referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
      referral.reload
    end

    def draft_referral!
      super(prefix: "rf_notice_", hex: 4)
    end

    def complete_checklist_and_management!(referral)
      super(referral, approver: "usr_mgr_notice")
    end

    def mail_body_text(mail)
      if mail.multipart?
        mail.text_part&.decoded.to_s
      else
        mail.body.decoded.to_s
      end
    end

    def mail_encoded_payload(mail)
      [ mail.subject, mail_body_text(mail), mail.encoded ].join("\n")
    end

    def extract_link(body)
      body[%r{https://portal\.example\.test/invitations/[A-Za-z0-9_-]+}]
    end

    def refused_message
      yield
      flunk "expected ReferralDeliveryPort::Refused"
    rescue ReferralDeliveryPort::Refused => error
      error.message
    end

    def restore_provider_notice_mailer_deliver_callbacks!
      ProviderNoticeMailer.reset_callbacks(:deliver)
    end

    def phi_forbidden_strings
      [
        PHI_PATIENT_ID,
        PHI_DISPLAY_NAME,
        PHI_DIAGNOSIS,
        PHI_SERVICE,
        PHI_DOB.iso8601,
        "2001-03-17",
        "03/17/2001",
        "March 17, 2001",
        "17-Mar-2001",
        "20010317",
        "Mar 17 2001"
      ]
    end
  end
end
