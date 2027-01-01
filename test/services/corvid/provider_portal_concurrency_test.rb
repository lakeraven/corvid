# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# corvid#1274: portal mutations and staff fulfilment reports contend on the referral row.
class Corvid::ProviderPortalConcurrencyTest < ActiveSupport::TestCase
  include CaseReferralBuilders

  self.use_transactional_tests = false

  TENANT = "tnt_pp_conc_1274"
  FACILITY = "fac_pp_conc_1274"
  USER = "portal.user.conc"
  SEEN_ON = Date.new(2027, 1, 20)
  CLOCK = Time.utc(2027, 2, 1, 12, 0, 0)
  JOIN_TIMEOUT = 30
  SIGNAL_TIMEOUT = 15

  setup do
    travel_to CLOCK
  end

  teardown do
    travel_back
    clean_corvid_tables!
  end

  test "staff record_external_report! waits on referral row lock held in another transaction" do
    _org, referral = addressed_referral!("rf_pp_conc_lock")
    holder_ready = Queue.new
    holder_release = Queue.new
    staff_error = Queue.new

    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        with_tenant(TENANT) do
          Corvid::PrcReferral.transaction do
            Corvid::PrcReferral.lock.find(referral.id)
            holder_ready << :held
            holder_release.pop
          end
        end
      end
    end

    assert_equal :held, Timeout.timeout(SIGNAL_TIMEOUT) { holder_ready.pop }

    staff = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        with_tenant(TENANT) do
          Corvid::PrcReferral.transaction do
            ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = '1s'")
            Corvid::ReferralFulfilment.record_external_report!(
              Corvid::PrcReferral.find(referral.id),
              source: "staff",
              outcome: "not_delivered",
              reported_at: Time.current
            )
          end
        end
      rescue ActiveRecord::LockWaitTimeout => error
        staff_error << error
      end
    end

    begin
      error = Timeout.timeout(SIGNAL_TIMEOUT) { staff_error.pop }
      assert_instance_of ActiveRecord::LockWaitTimeout, error
    ensure
      holder_release << :go
      holder.join(JOIN_TIMEOUT)
      staff.join(JOIN_TIMEOUT)
    end
  end

  test "staff fulfilment report cannot commit while portal record_seen holds referral lock" do
    org, referral = addressed_referral!("rf_pp_conc_portal")
    svc = portal(org)
    reports_before = Corvid::ReferralFulfilmentReport.uncached { Corvid::ReferralFulfilmentReport.unscoped.count }
    portal_at_report = Queue.new
    portal_release = Queue.new
    staff_finished = Queue.new
    portal_thread = nil
    staff = nil
    original_record = Corvid::ReferralFulfilment.method(:record_external_report!)

    Corvid::ReferralFulfilment.singleton_class.define_method(:record_external_report!) do |referral, source:, outcome:, reported_at:, detail: nil|
      if source == "receiving_specialist"
        portal_at_report << :blocked
        portal_release.pop
      end
      original_record.call(referral, source: source, outcome: outcome, reported_at: reported_at, detail: detail)
    end

    begin
      portal_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          with_tenant(TENANT) { svc.record_seen(referral.id, on: SEEN_ON) }
        end
      end

      assert_equal :blocked, Timeout.timeout(SIGNAL_TIMEOUT) { portal_at_report.pop }

      staff = Thread.new do
        begin
          ActiveRecord::Base.connection_pool.with_connection do
            with_tenant(TENANT) do
              Corvid::PrcReferral.transaction do
                ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = '3s'")
                Corvid::ReferralFulfilment.record_external_report!(
                  Corvid::PrcReferral.find(referral.id),
                  source: "staff",
                  outcome: "not_delivered",
                  reported_at: Time.current
                )
              end
            end
          end
        ensure
          staff_finished << :done
        end
      end

      sleep 0.3
      assert portal_thread.alive?, "portal transaction finished while paused before fulfilment insert"
      assert staff.alive?, "staff insert finished while portal still holds the referral lock"
      assert_equal reports_before, Corvid::ReferralFulfilmentReport.uncached { Corvid::ReferralFulfilmentReport.unscoped.count }

      portal_release << :go
      assert portal_thread.join(JOIN_TIMEOUT), "portal thread did not finish"
      assert staff.join(JOIN_TIMEOUT), "staff thread did not finish"
      assert_equal :done, Timeout.timeout(SIGNAL_TIMEOUT) { staff_finished.pop }
      assert_operator Corvid::ReferralFulfilmentReport.uncached { Corvid::ReferralFulfilmentReport.unscoped.count }, :>=, reports_before + 2
    ensure
      Corvid::ReferralFulfilment.singleton_class.define_method(:record_external_report!, original_record)
      portal_release << :go if portal_thread&.alive?
      portal_thread&.join(JOIN_TIMEOUT)
      staff&.join(JOIN_TIMEOUT)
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
      tenant_identifier: TENANT,
      **attrs
    )
  end

  def address!(referral, network_provider)
    Corvid::ProviderPortal::Addressing.address!(
      tenant: TENANT,
      referral: referral,
      network_provider: network_provider
    )
  end

  def addressed_referral!(identifier)
    with_tenant(TENANT) do
      org = network_provider!("org_#{identifier}")
      referral = authorized_referral!(identifier)
      address!(referral, org)
      [ org, referral ]
    end
  end

  def portal(network_provider)
    Corvid::ProviderPortal::Referrals.new(
      tenant: TENANT,
      network_provider_id: network_provider.id,
      user_identifier: USER
    )
  end
end
