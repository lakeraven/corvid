# frozen_string_literal: true

require "test_helper"

# corvid#118: social care referral workflow (screen → identify → route → outcome → close).
# Separate from PRC: no budget authorization, no medical priority, community resource routing.
class Corvid::SocialCareReferralTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  TENANT = "tnt_118"
  OTHER_TENANT = "tnt_118_other"
  FACILITY = "fac_118"
  PATIENT = "pt_118_a"
  RESOURCE = "res_118_a"
  T0 = Time.utc(2026, 6, 10, 14, 0, 0)

  PRC_ONLY_COLUMNS = %w[
    estimated_cost_cents currency_iso priority priority_system case_id
    referral_identifier medical_priority
  ].freeze

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def create_referral(patient: PATIENT, facility: FACILITY)
    Corvid::SocialCareReferral.create!(facility_identifier: facility, patient_identifier: patient)
  end

  def raw_row(overrides = {})
    now = T0
    {
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      patient_identifier: "pt_118_raw",
      status: "screened",
      need_category: nil,
      part2_restricted: true,
      created_at: now,
      updated_at: now
    }.merge(overrides)
  end

  def housing_need_identified!(patient: PATIENT)
    referral = create_referral(patient: patient)
    assert referral.identify_need!("housing"), referral.errors.full_messages.inspect
    referral.reload
  end

  def with_raising_adapter
    adapter = Object.new
    adapter.define_singleton_method(:method_missing) { |*_| raise "outside adapter call" }
    previous = Corvid.adapter
    Corvid.configure { |c| c.adapter = adapter }
    yield
  ensure
    Corvid.configure { |c| c.adapter = previous }
  end

  # -- constants and schema -------------------------------------------------

  test "need, outcome and status codes match the issue lists" do
    assert_equal %w[housing food transportation behavioral_health substance_use_treatment],
                 Corvid::SocialCareReferral::NEED_CATEGORIES
    assert_equal %w[behavioral_health substance_use_treatment],
                 Corvid::SocialCareReferral::PART2_POSSIBLE_CATEGORIES
    assert_equal %w[screened need_identified routed outcome_recorded closed],
                 Corvid::SocialCareReferral::STATUSES
    assert_equal %w[connected not_connected], Corvid::SocialCareReferral::CONNECTION_OUTCOMES
    assert_equal %w[met partially_met not_met not_determined], Corvid::SocialCareReferral::NEED_OUTCOMES
    assert_equal %w[no_need_identified patient_declined no_resource_available loop_closed],
                 Corvid::SocialCareReferral::CLOSURE_REASONS
  end

  test "table is corvid_social_care_referrals with pinned columns and no PRC fields" do
    assert_equal "corvid_social_care_referrals", Corvid::SocialCareReferral.table_name
    expected = %w[
      id tenant_identifier facility_identifier patient_identifier status need_category
      part2_restricted community_resource_identifier connection_outcome need_outcome
      closure_reason routed_at outcome_recorded_at closed_at created_at updated_at
    ]
    assert_equal expected.sort, Corvid::SocialCareReferral.column_names.sort
    PRC_ONLY_COLUMNS.each do |col|
      refute_includes Corvid::SocialCareReferral.column_names, col
    end
  end

  test "part2_restricted is NOT NULL at the database" do
    cols = Corvid::SocialCareReferral.columns_hash
    assert_equal false, cols.fetch("part2_restricted").null, "part2_restricted should be NOT NULL"
  end

  # -- tenant isolation -----------------------------------------------------

  test "queries without tenant context raise MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::SocialCareReferral.first
    end
  end

  test "a referral in tenant A is invisible from tenant B" do
    referral_id = nil
    with_tenant(TENANT) { referral_id = create_referral.id }

    with_tenant(OTHER_TENANT) do
      assert_nil Corvid::SocialCareReferral.find_by(id: referral_id)
      refute Corvid::SocialCareReferral.exists?(referral_id)
    end
  end

  test "tenant_identifier defaults from context on create" do
    with_tenant(TENANT) do
      referral = create_referral
      assert_equal TENANT, referral.tenant_identifier
    end
  end

  # -- creation -------------------------------------------------------------

  test "a new referral starts screened with nullable need_category" do
    with_tenant(TENANT) do
      referral = create_referral
      assert_equal "screened", referral.status
      assert_nil referral.need_category
    end
  end

  test "patient_identifier is required" do
    with_tenant(TENANT) do
      referral = Corvid::SocialCareReferral.new(facility_identifier: FACILITY, patient_identifier: nil)
      refute referral.save
      assert referral.errors[:patient_identifier].any?

      referral = Corvid::SocialCareReferral.new(facility_identifier: FACILITY, patient_identifier: "")
      refute referral.save
      assert referral.errors[:patient_identifier].any?
    end
  end

  test "an unknown need_category on assign is refused" do
    with_tenant(TENANT) do
      referral = Corvid::SocialCareReferral.new(
        facility_identifier: FACILITY, patient_identifier: PATIENT, need_category: "childcare"
      )
      refute referral.save
      assert referral.errors[:need_category].any?
    end
  end

  # -- part 2 flag (fail closed) --------------------------------------------

  test "part2_restricted is true when need_category is nil or Part 2 possible" do
    with_tenant(TENANT) do
      assert create_referral.reload.part2_restricted

      referral = create_referral(patient: "pt_118_bh")
      assert referral.identify_need!("behavioral_health")
      assert referral.reload.part2_restricted

      referral = create_referral(patient: "pt_118_su")
      assert referral.identify_need!("substance_use_treatment")
      assert referral.reload.part2_restricted
    end
  end

  test "part2_restricted is false only for housing food and transportation" do
    with_tenant(TENANT) do
      %w[housing food transportation].each do |category|
        referral = create_referral(patient: "pt_118_#{category}")
        assert referral.identify_need!(category)
        refute referral.reload.part2_restricted, category
      end
    end
  end

  test "assigning part2_restricted false still persists true when category is nil or Part 2 possible" do
    with_tenant(TENANT) do
      screened = create_referral(patient: "pt_118_p2_nil")
      screened.part2_restricted = false
      assert screened.save
      assert_equal true, screened.reload.part2_restricted

      bh = create_referral(patient: "pt_118_p2_bh")
      bh.need_category = "behavioral_health"
      bh.status = "need_identified"
      bh.part2_restricted = false
      assert bh.save
      assert_equal true, bh.reload.part2_restricted

      su = create_referral(patient: "pt_118_p2_su")
      assert su.identify_need!("substance_use_treatment")
      su.part2_restricted = false
      assert su.save
      assert_equal true, su.reload.part2_restricted
    end
  end

  test "database rejects part2_restricted false with nil need_category" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([ raw_row(part2_restricted: false, need_category: nil) ])
      end
    end
  end

  test "database rejects part2_restricted false with behavioral_health" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(
            status: "need_identified", need_category: "behavioral_health", part2_restricted: false
          )
        ])
      end
    end
  end

  test "database rejects part2_restricted false with substance_use_treatment" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(
            status: "need_identified", need_category: "substance_use_treatment", part2_restricted: false
          )
        ])
      end
    end
  end

  test "database rejects a part2_restricted row with a community_resource_identifier" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(
            status: "routed", need_category: "substance_use_treatment", part2_restricted: true,
            community_resource_identifier: "res_118_x"
          )
        ])
      end

      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(
            status: "screened", need_category: nil, part2_restricted: true,
            community_resource_identifier: "res_118_x"
          )
        ])
      end
    end
  end

  test "a Part 2 referral cannot gain a resource by direct assignment" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_p2_assign")
      assert referral.identify_need!("behavioral_health")
      referral.community_resource_identifier = RESOURCE

      saved = false
      ActiveRecord::Base.transaction(requires_new: true) do
        begin
          saved = referral.save
        rescue ActiveRecord::StatementInvalid
          saved = false
        end
      end
      refute saved
      assert_nil referral.reload.community_resource_identifier
    end
  end

  test "need_category cannot change once set" do
    with_tenant(TENANT) do
      referral = housing_need_identified!

      referral.need_category = "substance_use_treatment"
      refute referral.save
      assert_equal "housing", referral.reload.need_category

      referral = create_referral(patient: "pt_118_su_lock")
      assert referral.identify_need!("substance_use_treatment")
      referral.need_category = "housing"
      refute referral.save
      assert_equal "substance_use_treatment", referral.reload.need_category
    end
  end

  # -- identify_need! -------------------------------------------------------

  test "identify_need! moves screened to need_identified and sets need_category" do
    with_tenant(TENANT) do
      referral = create_referral
      assert_equal true, referral.identify_need!("food")
      referral.reload
      assert_equal "need_identified", referral.status
      assert_equal "food", referral.need_category
    end
  end

  test "identify_need! refuses blank or unknown categories" do
    with_tenant(TENANT) do
      referral = create_referral
      [ nil, "", "   ", "invalid" ].each do |bad|
        refute referral.identify_need!(bad)
        assert referral.errors[:need_category].any? || referral.errors[:base].any?
        referral.reload
        assert_equal "screened", referral.status
        assert_nil referral.need_category
      end
    end
  end

  test "identify_need! is refused from any state other than screened" do
    with_tenant(TENANT) do
      referral = housing_need_identified!
      refute referral.identify_need!("food")
      assert_equal "need_identified", referral.reload.status
      assert_equal "housing", referral.need_category
    end
  end

  # -- route! ---------------------------------------------------------------

  test "route! moves need_identified to routed stores resource and sets routed_at" do
    with_tenant(TENANT) do
      referral = housing_need_identified!
      travel_to(T0) do
        with_raising_adapter do
          assert_no_enqueued_jobs do
            assert_equal true, referral.route!(RESOURCE)
          end
        end
      end
      referral.reload
      assert_equal "routed", referral.status
      assert_equal RESOURCE, referral.community_resource_identifier
      assert_equal T0, referral.routed_at
    end
  end

  test "route! refuses blank community_resource_identifier" do
    with_tenant(TENANT) do
      referral = housing_need_identified!
      [ nil, "", "   " ].each do |blank|
        refute referral.route!(blank)
        referral.reload
        assert_equal "need_identified", referral.status
        assert_nil referral.community_resource_identifier
      end
    end
  end

  test "route! is refused when not in need_identified" do
    with_tenant(TENANT) do
      screened = create_referral(patient: "pt_118_route_scr")
      refute screened.route!(RESOURCE)
      assert_equal "screened", screened.reload.status

      referral = housing_need_identified!
      travel_to(T0) do
        assert referral.route!(RESOURCE)
      end
      referral.reload
      refute referral.route!("res_118_other")
      assert_equal "routed", referral.reload.status
    end
  end

  test "route! is always refused when part2_restricted and stores nothing" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_part2_route")
      assert referral.identify_need!("behavioral_health")

      with_raising_adapter do
        assert_no_enqueued_jobs do
          refute referral.route!(RESOURCE)
        end
      end
      assert referral.errors[:base].any? || referral.errors[:part2_restricted].any?
      referral.reload
      assert_equal "need_identified", referral.status
      assert_nil referral.community_resource_identifier
      assert_nil referral.routed_at
    end
  end

  # -- record_outcome! ------------------------------------------------------

  test "record_outcome! moves routed to outcome_recorded with both outcomes and timestamp" do
    with_tenant(TENANT) do
      referral = housing_need_identified!
      travel_to(T0) { assert referral.route!(RESOURCE) }
      travel_to(T0 + 1.day) do
        assert_equal true, referral.record_outcome!(connection: "connected", need: "met")
      end
      referral.reload
      assert_equal "outcome_recorded", referral.status
      assert_equal "connected", referral.connection_outcome
      assert_equal "met", referral.need_outcome
      assert_equal T0 + 1.day, referral.outcome_recorded_at
    end
  end

  test "record_outcome! refuses nil blank or unknown connection or need values" do
    with_tenant(TENANT) do
      referral = housing_need_identified!
      travel_to(T0) { assert referral.route!(RESOURCE) }

      [
        { connection: nil, need: "met" },
        { connection: "", need: "met" },
        { connection: "connected", need: nil },
        { connection: "connected", need: "" },
        { connection: "maybe", need: "met" },
        { connection: "connected", need: "unknown" }
      ].each do |attrs|
        refute referral.record_outcome!(**attrs)
        referral.reload
        assert_equal "routed", referral.status
        assert_nil referral.connection_outcome
        assert_nil referral.need_outcome
        assert_nil referral.outcome_recorded_at
      end
    end
  end

  test "not_determined is an explicit allowed need outcome" do
    with_tenant(TENANT) do
      referral = housing_need_identified!
      travel_to(T0) { assert referral.route!(RESOURCE) }
      assert referral.record_outcome!(connection: "not_connected", need: "not_determined")
      referral.reload
      assert_equal "not_connected", referral.connection_outcome
      assert_equal "not_determined", referral.need_outcome
    end
  end

  test "connected and met never appear unless explicitly passed in" do
    with_tenant(TENANT) do
      referral = housing_need_identified!
      travel_to(T0) { assert referral.route!(RESOURCE) }
      referral.reload
      assert_nil referral.connection_outcome
      assert_nil referral.need_outcome

      assert referral.record_outcome!(connection: "not_connected", need: "not_met")
      referral.reload
      refute_equal "connected", referral.connection_outcome
      refute_equal "met", referral.need_outcome
    end
  end

  test "record_outcome! is refused outside routed status" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_out_scr")
      refute referral.record_outcome!(connection: "connected", need: "met")
      assert_equal "screened", referral.reload.status
    end
  end

  # -- close! ---------------------------------------------------------------

  test "close! no_need_identified only from screened" do
    with_tenant(TENANT) do
      travel_to(T0) do
        referral = create_referral
        assert referral.close!("no_need_identified")
        referral.reload
        assert_equal "closed", referral.status
        assert_equal "no_need_identified", referral.closure_reason
        assert_equal T0, referral.closed_at
      end

      referral = housing_need_identified!
      refute referral.close!("no_need_identified")
      assert_equal "need_identified", referral.reload.status
    end
  end

  test "close! patient_declined and no_resource_available from screened need_identified or routed" do
    with_tenant(TENANT) do
      %w[patient_declined no_resource_available].each do |reason|
        referral = create_referral(patient: "pt_118_#{reason}_scr")
        assert referral.close!(reason), reason
        assert_equal "closed", referral.reload.status
        assert_equal reason, referral.closure_reason

        referral = housing_need_identified!
        assert referral.close!(reason), reason
        assert_equal "closed", referral.reload.status

        referral = housing_need_identified!(patient: "pt_118_#{reason}_rt")
        travel_to(T0) { assert referral.route!(RESOURCE) }
        assert referral.close!(reason), reason
        assert_equal "closed", referral.reload.status
      end
    end
  end

  test "close! loop_closed only from outcome_recorded" do
    with_tenant(TENANT) do
      referral = housing_need_identified!
      travel_to(T0) { assert referral.route!(RESOURCE) }
      assert referral.record_outcome!(connection: "connected", need: "partially_met")
      assert referral.close!("loop_closed")
      assert_equal "closed", referral.reload.status
      assert_equal "loop_closed", referral.closure_reason
    end
  end

  test "close! loop_closed is refused before outcome_recorded" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_loop_scr")
      refute referral.close!("loop_closed")

      referral = housing_need_identified!
      refute referral.close!("loop_closed")
    end
  end

  test "close! refuses blank unknown reasons and closing an already closed referral" do
    with_tenant(TENANT) do
      referral = create_referral
      assert referral.close!("no_need_identified")

      [ nil, "", "   ", "cancelled" ].each do |bad|
        refute referral.close!(bad)
        assert_equal "closed", referral.reload.status
      end
    end
  end

  # -- database check constraints -------------------------------------------

  test "database rejects unknown status" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([ raw_row(status: "submitted") ])
      end
    end
  end

  test "database rejects unknown need_category" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(status: "need_identified", need_category: "childcare", part2_restricted: false)
        ])
      end
    end
  end

  test "database rejects need_identified status with null need_category" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([ raw_row(status: "need_identified", need_category: nil) ])
      end
    end
  end

  test "database rejects unknown connection_outcome" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(status: "routed", need_category: "housing", part2_restricted: false,
                  connection_outcome: "maybe")
        ])
      end
    end
  end

  test "database rejects unknown need_outcome" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(status: "outcome_recorded", need_category: "housing", part2_restricted: false,
                  need_outcome: "unknown")
        ])
      end
    end
  end

  test "database rejects unknown closure_reason" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(status: "closed", closure_reason: "gave_up")
        ])
      end
    end
  end

  test "database accepts a valid screened row" do
    with_tenant(TENANT) do
      Corvid::SocialCareReferral.insert_all([ raw_row ])
      assert_equal 1, Corvid::SocialCareReferral.count
    end
  end
end
