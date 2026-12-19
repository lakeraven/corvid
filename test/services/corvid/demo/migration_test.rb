# frozen_string_literal: true

require "test_helper"

# Red-first spec for the reusable PRC governed-migration demo (seed +
# orchestration). Proves the sovereignty gate is real: the consented hero
# migrates and the INJECTED target actually receives the consented entries;
# the non-consented hero HALTS with a "denied" audit Determination and NOTHING
# reaches the target. Uses the in-process StubMigrationTarget so it runs offline.
class Corvid::Demo::MigrationTest < ActiveSupport::TestCase
  TENANT = "tnt_broken_rock_demo_test"
  LEGACY_HERO_IDS = %w[pt_broken_rock_hero_1 pt_broken_rock_hero_2].freeze

  setup do
    Corvid.configure { |c| c.adapter = Corvid::Adapters::MockAdapter.new }
  end

  test "consented hero migrates and the target receives the consented entries" do
    target = Corvid::Demo::StubMigrationTarget.new
    outcomes = Corvid::Demo::Migration.run!(tenant: TENANT, target: target)

    hero1 = outcomes.find(&:consented)
    assert hero1.result.migrated?, "Expected the consented hero to migrate"

    with_tenant(TENANT) do
      kase = Corvid::Case.find_by!(patient_identifier: hero1.patient_ref)
      assert_equal "approved", kase.reload.latest_determination.outcome
    end

    hero1_call = target.calls.find { |c| c[:patient_ref] == hero1.patient_ref }
    assert hero1_call, "Expected the target to receive hero-1's bundle"
    assert_equal %w[Patient Condition Observation],
                 hero1_call[:bundle].entries.map(&:resource_type),
                 "the target must receive exactly the consented entries"
  end

  test "non-consented hero halts and records a denied determination" do
    target = Corvid::Demo::StubMigrationTarget.new
    outcomes = Corvid::Demo::Migration.run!(tenant: TENANT, target: target)

    hero2 = outcomes.reject(&:consented).first
    assert hero2.result.halted?, "Expected the non-consented hero to halt"

    with_tenant(TENANT) do
      kase = Corvid::Case.find_by!(patient_identifier: hero2.patient_ref)
      assert_equal "denied", kase.reload.latest_determination.outcome
    end

    assert target.calls.none? { |c| c[:patient_ref] == hero2.patient_ref },
           "non-consented hero data must NEVER reach the target"
  end

  test "reset! removes the seeded hero cases" do
    Corvid::Demo::Migration.seed!(tenant: TENANT)
    Corvid::Demo::Migration.reset!(tenant: TENANT)
    with_tenant(TENANT) do
      assert_equal 0,
                   Corvid::Case.where(patient_identifier: Corvid::Demo::Migration::HEROES.keys).count
    end
  end

  test "reset! leaves pt_demo_001 at the demo facility because migration never seeded that id" do
    adapter_only_id = "pt_demo_001"

    with_tenant(TENANT) do
      Corvid::Demo::Migration.seed!(tenant: TENANT)
      Corvid::Case.create!(
        tenant_identifier: TENANT,
        facility_identifier: Corvid::Demo::Migration::FACILITY,
        patient_identifier: adapter_only_id,
        status: "active",
        lifecycle_status: "intake",
        intake_at: Time.current
      )
    end

    Corvid::Demo::Migration.reset!(tenant: TENANT)

    with_tenant(TENANT) do
      assert Corvid::Case.exists?(
        tenant_identifier: TENANT,
        facility_identifier: Corvid::Demo::Migration::FACILITY,
        patient_identifier: adapter_only_id
      ), "reset! must not delete #{adapter_only_id}; demo migration never creates that patient"
      assert_equal 0, Corvid::Case.where(patient_identifier: Corvid::Demo::Migration::HEROES.keys).count
    end
  end

  test "reset! removes legacy underscore Broken Rock hero cases at the demo facility alongside current heroes" do
    with_tenant(TENANT) do
      LEGACY_HERO_IDS.each do |patient_ref|
        Corvid::Case.find_or_create_by!(
          tenant_identifier: TENANT,
          facility_identifier: Corvid::Demo::Migration::FACILITY,
          patient_identifier: patient_ref
        ) do |c|
          c.status = "active"
          c.lifecycle_status = "intake"
          c.intake_at = Time.current
        end
      end
      Corvid::Demo::Migration.seed!(tenant: TENANT)
      assert_equal 4, Corvid::Case.where(patient_identifier: LEGACY_HERO_IDS + Corvid::Demo::Migration::HEROES.keys).count
    end

    Corvid::Demo::Migration.reset!(tenant: TENANT)
    with_tenant(TENANT) do
      assert_equal 0, Corvid::Case.where(patient_identifier: LEGACY_HERO_IDS + Corvid::Demo::Migration::HEROES.keys).count
    end
  end

  NON_SEEDED_DEMO_ADAPTER_IDS = %w[pt_demo_001 pt_demo_other pt_demo_unknown].freeze

  test "reset! deletes only demo-seeded rows within tenant and facility scope" do
    other_tenant = "#{TENANT}_other"
    other_facility = "fac_other_demo_scope"
    legacy_at_demo_facility = LEGACY_HERO_IDS.first

    with_tenant(TENANT) do
      Corvid::Demo::Migration.seed!(tenant: TENANT)
      NON_SEEDED_DEMO_ADAPTER_IDS.each do |patient_ref|
        Corvid::Case.create!(
          tenant_identifier: TENANT,
          facility_identifier: other_facility,
          patient_identifier: patient_ref,
          status: "active",
          lifecycle_status: "intake",
          intake_at: Time.current
        )
      end
      Corvid::Case.create!(
        tenant_identifier: TENANT,
        facility_identifier: other_facility,
        patient_identifier: legacy_at_demo_facility,
        status: "active",
        lifecycle_status: "intake",
        intake_at: Time.current
      )
    end

    with_tenant(other_tenant) do
      Corvid::Case.create!(
        tenant_identifier: other_tenant,
        facility_identifier: Corvid::Demo::Migration::FACILITY,
        patient_identifier: Corvid::Demo::Migration::HEROES.keys.first,
        status: "active",
        lifecycle_status: "intake",
        intake_at: Time.current
      )
    end

    removed = Corvid::Demo::Migration.reset!(tenant: TENANT)

    with_tenant(TENANT) do
      assert_operator removed, :>=, 2, "reset! must remove seeded heroes at the demo facility"
      NON_SEEDED_DEMO_ADAPTER_IDS.each do |patient_ref|
        assert Corvid::Case.exists?(patient_identifier: patient_ref, facility_identifier: other_facility),
               "reset! must not delete #{patient_ref} (adapter test id, never seeded by Migration)"
      end
      assert Corvid::Case.exists?(
        patient_identifier: legacy_at_demo_facility,
        facility_identifier: other_facility
      ), "legacy hero id at a non-demo facility must survive reset!"
      refute Corvid::Case.exists?(
        patient_identifier: legacy_at_demo_facility,
        facility_identifier: Corvid::Demo::Migration::FACILITY
      ), "legacy hero id at the demo facility must be removed"
      assert_equal 0, Corvid::Case.where(patient_identifier: Corvid::Demo::Migration::HEROES.keys).count
    end

    with_tenant(other_tenant) do
      assert Corvid::Case.exists?(patient_identifier: Corvid::Demo::Migration::HEROES.keys.first),
             "cases in another tenant must not be deleted"
    end
  end

  test "reset then seed after a legacy-only database leaves exactly the current hero pair" do
    with_tenant(TENANT) do
      LEGACY_HERO_IDS.each do |patient_ref|
        Corvid::Case.find_or_create_by!(
          tenant_identifier: TENANT,
          facility_identifier: Corvid::Demo::Migration::FACILITY,
          patient_identifier: patient_ref
        ) do |c|
          c.status = "active"
          c.lifecycle_status = "intake"
          c.intake_at = Time.current
        end
      end
    end

    Corvid::Demo::Migration.reset!(tenant: TENANT)
    Corvid::Demo::Migration.seed!(tenant: TENANT)
    with_tenant(TENANT) do
      assert_equal 2, Corvid::Case.where(patient_identifier: Corvid::Demo::Migration::HEROES.keys).count
      LEGACY_HERO_IDS.each do |legacy_id|
        refute Corvid::Case.exists?(patient_identifier: legacy_id),
               "expected legacy hero #{legacy_id} to be removed"
      end
    end
  end
  test "reset! removes a hero referral's patient notifications instead of raising" do
    referral = nil
    with_tenant(TENANT) do
      Corvid::Demo::Migration.seed!(tenant: TENANT)
      hero = Corvid::Case.find_by!(patient_identifier: Corvid::Demo::Migration::HEROES.keys.first)
      referral = create_notified_referral!(hero)
    end

    assert_nothing_raised { Corvid::Demo::Migration.reset!(tenant: TENANT) }

    with_tenant(TENANT) do
      assert_equal 0, Corvid::Case.where(patient_identifier: Corvid::Demo::Migration::HEROES.keys).count
    end
    assert_equal 0, Corvid::PatientNotification.unscoped.where(prc_referral_id: referral.id).count
  end

  test "reset! leaves patient notifications for non-hero cases and other tenants" do
    other_tenant = "#{TENANT}_notifications_other"
    non_hero_referral = nil
    other_tenant_referral = nil

    with_tenant(TENANT) do
      Corvid::Demo::Migration.seed!(tenant: TENANT)
      non_hero = Corvid::Case.create!(
        tenant_identifier: TENANT,
        facility_identifier: Corvid::Demo::Migration::FACILITY,
        patient_identifier: "pt_demo_non_hero_notified",
        status: "active",
        lifecycle_status: "intake",
        intake_at: Time.current
      )
      non_hero_referral = create_notified_referral!(non_hero)
    end

    with_tenant(other_tenant) do
      other_hero = Corvid::Case.create!(
        tenant_identifier: other_tenant,
        facility_identifier: Corvid::Demo::Migration::FACILITY,
        patient_identifier: Corvid::Demo::Migration::HEROES.keys.first,
        status: "active",
        lifecycle_status: "intake",
        intake_at: Time.current
      )
      other_tenant_referral = create_notified_referral!(other_hero)
    end

    Corvid::Demo::Migration.reset!(tenant: TENANT)

    assert_equal 1, Corvid::PatientNotification.unscoped.where(prc_referral_id: non_hero_referral.id).count,
                 "a non-hero case's notification in the demo tenant must survive reset!"
    assert_equal 1, Corvid::PatientNotification.unscoped.where(prc_referral_id: other_tenant_referral.id).count,
                 "a notification in another tenant must survive reset!"
  end

  private

  # A submitted referral with its referral_submitted notification, emitted
  # through the service under the current tenant.
  def create_notified_referral!(kase)
    referral = Corvid::PrcReferral.create!(
      case: kase,
      referral_identifier: "SR-DEMO-PN-#{SecureRandom.hex(4)}",
      facility_identifier: Corvid::Demo::Migration::FACILITY,
      status: "submitted"
    )
    result = Corvid::ReferralNotificationService.new.notify_status_change(referral)
    assert_equal :emitted, result.outcome, "fixture notification was not emitted"
    referral
  end
end
