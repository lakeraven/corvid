# frozen_string_literal: true

require "test_helper"

# corvid#118 amendment 2: integrity guards — status and lifecycle fields must
# change only through identify_need!, route!, record_outcome!, and close!.
class Corvid::SocialCareReferralIntegrityTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  TENANT = "tnt_118"
  OTHER_TENANT = "tnt_118_other"
  FACILITY = "fac_118"
  PATIENT = "pt_118_a"
  RESOURCE = "res_118_x"
  T0 = Time.utc(2026, 6, 10, 14, 0, 0)

  LIFECYCLE_ATTRS = %w[
    status need_category part2_restricted community_resource_identifier
    connection_outcome need_outcome closure_reason routed_at outcome_recorded_at closed_at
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

  def routed_housing!(patient: PATIENT, resource: RESOURCE)
    referral = housing_need_identified!(patient: patient)
    travel_to(T0) { assert referral.route!(resource), referral.errors.full_messages.inspect }
    referral.reload
  end

  def lifecycle_snapshot(referral)
    referral.attributes.slice(*LIFECYCLE_ATTRS)
  end

  def assert_lifecycle_update_refused(referral)
    before = lifecycle_snapshot(referral.reload)
    yield
    assert_equal before, lifecycle_snapshot(referral.reload)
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

  def behavioral_health_need_identified!(patient: "pt_118_bh")
    referral = create_referral(patient: patient)
    assert referral.identify_need!("behavioral_health"), referral.errors.full_messages.inspect
    referral.reload
  end

  def housing_row(**overrides)
    raw_row(status: "need_identified", need_category: "housing", part2_restricted: false, **overrides)
  end

  # -- A. status moves only through transition methods -----------------------

  test "from screened direct update to routed is refused" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_a1")
      assert_lifecycle_update_refused(referral) do
        refute referral.update(
          status: "routed", need_category: "housing",
          community_resource_identifier: RESOURCE, routed_at: Time.current
        )
      end
    end
  end

  test "from screened direct update to outcome_recorded is refused" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_a2")
      assert_lifecycle_update_refused(referral) do
        refute referral.update(
          need_category: "housing", status: "outcome_recorded",
          connection_outcome: "connected", need_outcome: "met", outcome_recorded_at: Time.current
        )
      end
    end
  end

  test "from screened direct update to closed is refused" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_a3")
      assert_lifecycle_update_refused(referral) do
        refute referral.update(
          status: "closed", closure_reason: "loop_closed", closed_at: Time.current
        )
      end
    end
  end

  test "from need_identified direct close as no_need_identified is refused" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_a4")
      assert_lifecycle_update_refused(referral) do
        refute referral.update(
          status: "closed", closure_reason: "no_need_identified", closed_at: Time.current
        )
      end
    end
  end

  test "from routed direct update to outcome_recorded without outcomes is refused" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_a5")
      assert_lifecycle_update_refused(referral) do
        refute referral.update(status: "outcome_recorded")
      end
    end
  end

  test "outcomes cannot be set on need_identified without record_outcome!" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_a6")
      assert_lifecycle_update_refused(referral) do
        refute referral.update(connection_outcome: "connected", need_outcome: "met")
      end
    end
  end

  test "community resource cannot be set on need_identified without route!" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_a7")
      assert_lifecycle_update_refused(referral) do
        refute referral.update(community_resource_identifier: RESOURCE)
      end
    end
  end

  test "need_category on screened cannot be set without identify_need!" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_a8")
      assert_lifecycle_update_refused(referral) do
        refute referral.update(need_category: "housing")
      end
    end
  end

  test "closed is terminal: cannot reopen or mutate attributes after close" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_a9a")
      travel_to(T0) { assert referral.close!("no_need_identified") }
      assert_lifecycle_update_refused(referral) do
        refute referral.update(status: "screened", closure_reason: nil, closed_at: nil)
      end

      housing = routed_housing!(patient: "pt_118_a9b")
      travel_to(T0) { assert housing.close!("patient_declined") }
      assert_lifecycle_update_refused(housing) do
        refute housing.update(need_category: "food")
      end
      facility_before = housing.reload.facility_identifier
      refute housing.update(facility_identifier: "fac_118_other")
      assert_equal facility_before, housing.reload.facility_identifier
    end
  end

  test "create with lifecycle fields does not persist a non-screened referral" do
    with_tenant(TENANT) do
      routed = Corvid::SocialCareReferral.create(
        patient_identifier: "pt_118_c",
        facility_identifier: FACILITY,
        status: "routed", need_category: "housing", community_resource_identifier: RESOURCE
      )
      refute routed.persisted?

      with_category = Corvid::SocialCareReferral.create(
        patient_identifier: "pt_118_d",
        facility_identifier: FACILITY,
        need_category: "housing"
      )
      refute with_category.persisted?
    end
  end

  test "patient_identifier is immutable after create and whitespace-only is refused on save" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_a11a")
      original = referral.patient_identifier
      assert_lifecycle_update_refused(referral) do
        refute referral.update(patient_identifier: "pt_118_other")
      end
      assert_equal original, referral.reload.patient_identifier

      blankish = Corvid::SocialCareReferral.new(
        facility_identifier: FACILITY, patient_identifier: "   "
      )
      refute blankish.save
      assert blankish.errors[:patient_identifier].any?
    end
  end

  test "positive control: full transition path and patient_declined from routed still work" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_a12a")
      assert referral.identify_need!("food")
      with_raising_adapter do
        assert_no_enqueued_jobs { assert referral.route!(RESOURCE) }
      end
      assert referral.record_outcome!(connection: "connected", need: "met")
      assert referral.close!("loop_closed")
      referral.reload
      assert_equal "closed", referral.status
      assert_equal "loop_closed", referral.closure_reason

      routed = routed_housing!(patient: "pt_118_a12b")
      assert routed.close!("patient_declined")
      assert_equal "closed", routed.reload.status
      assert_equal "patient_declined", routed.closure_reason
    end
  end

  # -- B. low-level column writes cannot rewrite lifecycle columns -----------

  test "update_columns and update_column refuse lifecycle column bypass on Part 2 need_identified" do
    with_tenant(TENANT) do
      referral = behavioral_health_need_identified!
      assert_raises(ActiveRecord::ActiveRecordError) do
        referral.update_columns(need_category: "housing", part2_restricted: false)
      end
      referral.reload
      assert_equal "behavioral_health", referral.need_category
      assert referral.part2_restricted

      assert_raises(ActiveRecord::ActiveRecordError) do
        referral.update_column(:part2_restricted, false)
      end
      assert referral.reload.part2_restricted

      assert_raises(ActiveRecord::ActiveRecordError) do
        referral.update_column(:status, "routed")
      end
      assert_equal "need_identified", referral.reload.status
      refute referral.route!(RESOURCE)
    end
  end

  # -- C. database status-field invariants (insert_all) ----------------------

  test "database rejects screened rows carrying routed outcome or close fields" do
    with_tenant(TENANT) do
      %i[
        community_resource_identifier routed_at connection_outcome need_outcome
        outcome_recorded_at closure_reason closed_at
      ].each do |field|
        value = field.to_s.end_with?("_at") ? T0 : (field == :closure_reason ? "loop_closed" : "connected")
        value = RESOURCE if field == :community_resource_identifier
        value = "met" if field == :need_outcome
        assert_db_rejects do
          Corvid::SocialCareReferral.insert_all([ raw_row(field => value) ])
        end
      end
    end
  end

  test "database rejects need_identified housing rows with route outcome or closure fields" do
    with_tenant(TENANT) do
      [
        { community_resource_identifier: RESOURCE },
        { routed_at: T0 },
        { connection_outcome: "connected" },
        { need_outcome: "met" },
        { outcome_recorded_at: T0 },
        { closure_reason: "patient_declined" }
      ].each do |extra|
        assert_db_rejects do
          Corvid::SocialCareReferral.insert_all([ housing_row(**extra) ])
        end
      end
    end
  end

  test "database rejects invalid routed housing rows" do
    with_tenant(TENANT) do
      base = housing_row(
        status: "routed", community_resource_identifier: RESOURCE, routed_at: T0
      )
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(status: "routed", routed_at: T0)
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(status: "routed", community_resource_identifier: RESOURCE)
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          base.merge(connection_outcome: "connected")
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          base.merge(closure_reason: "patient_declined")
        ])
      end
    end
  end

  test "database rejects invalid outcome_recorded housing rows" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(
            status: "outcome_recorded", community_resource_identifier: RESOURCE, routed_at: T0,
            connection_outcome: "connected", need_outcome: "met"
          )
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(
            status: "outcome_recorded", community_resource_identifier: RESOURCE, routed_at: T0,
            need_outcome: "met", outcome_recorded_at: T0
          )
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(
            status: "outcome_recorded", community_resource_identifier: RESOURCE, routed_at: T0,
            connection_outcome: "connected", outcome_recorded_at: T0
          )
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(
            status: "outcome_recorded", community_resource_identifier: RESOURCE, routed_at: T0,
            connection_outcome: "connected", need_outcome: "met", outcome_recorded_at: T0,
            closure_reason: "loop_closed"
          )
        ])
      end
    end
  end

  test "database rejects closed rows missing closure fields and non-closed rows with closure set" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([ housing_row(status: "closed", closed_at: T0) ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(status: "closed", closure_reason: "patient_declined")
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(closure_reason: "patient_declined", closed_at: T0)
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(status: "screened", closure_reason: "no_need_identified", closed_at: T0)
        ])
      end
    end
  end

  test "database rejects loop_closed without complete routing and outcome trail" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(
            status: "closed", closure_reason: "loop_closed", closed_at: T0,
            connection_outcome: "connected", outcome_recorded_at: T0,
            community_resource_identifier: RESOURCE, routed_at: T0
          )
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(
            status: "closed", closure_reason: "loop_closed", closed_at: T0,
            need_outcome: "met", outcome_recorded_at: T0,
            community_resource_identifier: RESOURCE, routed_at: T0
          )
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(
            status: "closed", closure_reason: "loop_closed", closed_at: T0,
            connection_outcome: "connected", need_outcome: "met",
            community_resource_identifier: RESOURCE, routed_at: T0
          )
        ])
      end
    end
  end

  test "database rejects no_need_identified closed rows that still carry need or resource" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(
            status: "closed", closure_reason: "no_need_identified", closed_at: T0,
            need_category: "housing", part2_restricted: false
          )
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(
            status: "closed", closure_reason: "no_need_identified", closed_at: T0,
            community_resource_identifier: RESOURCE
          )
        ])
      end
    end
  end

  test "database rejects patient_declined closed rows that carry outcomes" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          raw_row(
            status: "closed", closure_reason: "patient_declined", closed_at: T0,
            connection_outcome: "connected", need_outcome: "met"
          )
        ])
      end
    end
  end

  test "database rejects resource and routed_at mismatch on any status" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(community_resource_identifier: RESOURCE)
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(status: "routed", routed_at: T0)
        ])
      end
      assert_db_rejects do
        Corvid::SocialCareReferral.insert_all([
          housing_row(
            status: "outcome_recorded", routed_at: T0,
            connection_outcome: "connected", need_outcome: "met", outcome_recorded_at: T0
          )
        ])
      end
    end
  end

  test "positive control: insert_all accepts complete routed outcome_recorded and closed rows" do
    with_tenant(TENANT) do
      Corvid::SocialCareReferral.insert_all([
        housing_row(status: "routed", community_resource_identifier: RESOURCE, routed_at: T0)
      ])
      Corvid::SocialCareReferral.insert_all([
        housing_row(
          status: "outcome_recorded", community_resource_identifier: RESOURCE, routed_at: T0,
          connection_outcome: "connected", need_outcome: "met", outcome_recorded_at: T0
        )
      ])
      Corvid::SocialCareReferral.insert_all([
        housing_row(
          status: "closed", closure_reason: "loop_closed", closed_at: T0,
          community_resource_identifier: RESOURCE, routed_at: T0,
          connection_outcome: "connected", need_outcome: "met", outcome_recorded_at: T0
        )
      ])
      Corvid::SocialCareReferral.insert_all([
        raw_row(status: "closed", closure_reason: "no_need_identified", closed_at: T0)
      ])
      Corvid::SocialCareReferral.insert_all([
        raw_row(status: "closed", closure_reason: "patient_declined", closed_at: T0)
      ])
      assert_equal 5, Corvid::SocialCareReferral.count
    end
  end

  # -- D. concurrency, in-memory state, identity ----------------------------

  test "stale in-memory copies lose races on identify_need! and route!" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_d24a")
      id = referral.id
      a = Corvid::SocialCareReferral.find(id)
      b = Corvid::SocialCareReferral.find(id)

      assert a.identify_need!("substance_use_treatment")
      refute b.identify_need!("housing")
      b.reload
      assert_equal "substance_use_treatment", b.need_category
      assert b.part2_restricted

      refute b.route!(RESOURCE)
      assert_nil b.reload.community_resource_identifier
    end
  end

  test "stale routed copy cannot record_outcome! after another close with patient_declined" do
    with_tenant(TENANT) do
      referral = routed_housing!(patient: "pt_118_d24b")
      id = referral.id
      b = Corvid::SocialCareReferral.find(id)
      referral.close!("patient_declined")

      refute b.record_outcome!(connection: "connected", need: "met")
      b.reload
      assert_equal "closed", b.status
      assert_equal "patient_declined", b.closure_reason
      assert_nil b.connection_outcome
      assert_nil b.need_outcome
    end
  end

  test "in-memory status is not trusted for close!" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_d25")
      referral.status = "outcome_recorded"
      referral.need_category = "housing"
      refute referral.close!("loop_closed")
      referral.reload
      assert_equal "screened", referral.status
      assert_nil referral.need_category
    end
  end

  test "pending unsaved outcome attributes are not carried by route!" do
    with_tenant(TENANT) do
      referral = housing_need_identified!(patient: "pt_118_d26")
      referral.connection_outcome = "connected"
      referral.need_outcome = "met"
      refute referral.route!(RESOURCE)
      assert referral.errors[:base].any?
      referral.reload
      assert_equal "need_identified", referral.status
      assert_nil referral.connection_outcome
      assert_nil referral.need_outcome
      assert_nil referral.community_resource_identifier
    end
  end

  test "tenant facility and patient identifiers are fixed after create" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_d27")
      %w[tenant_identifier facility_identifier patient_identifier].each do |attr|
        other = case attr
        when "tenant_identifier" then OTHER_TENANT
        when "facility_identifier" then "fac_118_other"
        else "pt_118_other"
        end
        snapshot = referral.reload.attributes.slice(attr)
        refute referral.update(attr => other)
        assert_equal snapshot[attr], referral.reload.attributes[attr]
      end

      cross_tenant = Corvid::SocialCareReferral.create(
        patient_identifier: "pt_118_t",
        facility_identifier: FACILITY,
        tenant_identifier: OTHER_TENANT
      )
      refute cross_tenant.persisted?
    end

    with_tenant(OTHER_TENANT) do
      assert_equal 0, Corvid::SocialCareReferral.where(patient_identifier: "pt_118_t").count
    end
  end

  test "Part 2 referral refuses community_resource_identifier at model validation on save" do
    with_tenant(TENANT) do
      referral = behavioral_health_need_identified!(patient: "pt_118_d29a")
      referral.community_resource_identifier = RESOURCE
      refute referral.save
      assert referral.errors[:community_resource_identifier].any?
    end
  end

  test "identify_need! on closed no_need_identified referral returns false" do
    with_tenant(TENANT) do
      referral = create_referral(patient: "pt_118_d29b")
      assert referral.close!("no_need_identified")
      refute referral.identify_need!("food")
      assert_equal "closed", referral.reload.status
    end
  end
end
