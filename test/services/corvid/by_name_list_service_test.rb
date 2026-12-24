# frozen_string_literal: true

require "test_helper"

# corvid#335 (slice 1): by-name list of people with an active case in a given
# lifecycle stage, and when each was last touched. Hard surface (PHI, tenant
# isolation): the tenant is explicit and never filled from ambient context; a
# missing touchpoint is reported as "none recorded", never as a placeholder date.
class Corvid::ByNameListServiceTest < ActiveSupport::TestCase
  TENANT = "tnt_bnl_a"
  OTHER_TENANT = "tnt_bnl_b"
  FACILITY = "fac_bnl"
  LIFECYCLE = "active_followup"
  NONE_RECORDED = "none recorded"

  T1 = Time.utc(2026, 3, 1, 12)
  T2 = Time.utc(2026, 3, 5, 12)
  T3 = Time.utc(2026, 3, 9, 12)

  def make_case(patient:, status: "active", lifecycle_status: LIFECYCLE, tenant: TENANT)
    with_tenant(tenant) do
      kase = Corvid::Case.create!(
        patient_identifier: patient,
        facility_identifier: FACILITY,
        status: status
      )
      advance_lifecycle(kase, lifecycle_status)
    end
  end

  # A case is created in intake; reach any later stage through the model's
  # own transitions.
  def advance_lifecycle(kase, target)
    case target
    when "intake" then nil
    when "active_followup" then kase.activate!
    when "closure"
      kase.activate!
      kase.begin_closure!
    else raise ArgumentError, "no transition path to #{target.inspect}"
    end
    kase
  end

  def make_task(kase, status: "completed", completed_at: nil, tenant: kase.tenant_identifier)
    with_tenant(tenant) do
      attrs = { taskable: kase, description: "Synthetic follow-up", status: status }
      attrs[:completed_at] = completed_at if completed_at
      Corvid::Task.create!(attrs)
    end
  end

  def service(tenant: TENANT, lifecycle_status: LIFECYCLE)
    Corvid::ByNameListService.new(tenant: tenant, lifecycle_status: lifecycle_status)
  end

  def rows(**kwargs)
    service(**kwargs).rows
  end

  def row_for(result, patient)
    result.find { |r| r.patient_identifier == patient }
  end

  def counts
    with_tenant(TENANT) { [ Corvid::Case.unscoped.count, Corvid::Task.unscoped.count ] }
  end

  # -- API shape ----------------------------------------------------------------

  test "rows returns a frozen Array of Row value objects" do
    make_case(patient: "pt_bnl_1")

    result = rows
    assert_kind_of Array, result
    assert_predicate result, :frozen?
    assert_equal 1, result.size
    assert_instance_of Corvid::ByNameListService::Row, result.first
  end

  test "Row is a Data value object with the documented readers" do
    assert Corvid::ByNameListService::Row < Data
    kase = make_case(patient: "pt_bnl_1")
    make_task(kase, completed_at: T1)

    row = rows.first
    assert_equal "pt_bnl_1", row.patient_identifier
    assert_equal [ kase.id ], row.case_ids
    assert_equal LIFECYCLE, row.lifecycle_status
    assert_kind_of Time, row.last_touchpoint_at
    assert_equal T1, row.last_touchpoint_at
    assert_equal T1.iso8601, row.last_touchpoint
  end

  test "rows is read-only: no Case or Task is created, updated or deleted" do
    kase = make_case(patient: "pt_bnl_1")
    make_task(kase, completed_at: T1)
    make_case(patient: "pt_bnl_2", status: "closed")
    before_counts = counts
    before_updated = with_tenant(TENANT) do
      [ Corvid::Case.unscoped.maximum(:updated_at), Corvid::Task.unscoped.maximum(:updated_at) ]
    end

    rows

    assert_equal before_counts, counts
    after_updated = with_tenant(TENANT) do
      [ Corvid::Case.unscoped.maximum(:updated_at), Corvid::Task.unscoped.maximum(:updated_at) ]
    end
    assert_equal before_updated, after_updated
  end

  # -- Selection ----------------------------------------------------------------

  test "one row per person with an active case in the requested lifecycle status" do
    make_case(patient: "pt_bnl_1")
    make_case(patient: "pt_bnl_2")

    assert_equal %w[pt_bnl_1 pt_bnl_2], rows.map(&:patient_identifier).sort
  end

  test "inactive and closed cases are excluded even when lifecycle_status matches" do
    make_case(patient: "pt_bnl_1", status: "inactive")
    make_case(patient: "pt_bnl_2", status: "closed")
    make_case(patient: "pt_bnl_3", status: "active")

    assert_equal %w[pt_bnl_3], rows.map(&:patient_identifier)
  end

  test "cases in another lifecycle_status are excluded" do
    make_case(patient: "pt_bnl_1", lifecycle_status: "intake")
    make_case(patient: "pt_bnl_2", lifecycle_status: "closure")
    make_case(patient: "pt_bnl_3", lifecycle_status: LIFECYCLE)

    assert_equal %w[pt_bnl_3], rows.map(&:patient_identifier)
    assert_equal %w[pt_bnl_1], rows(lifecycle_status: "intake").map(&:patient_identifier)
  end

  test "a person with two matching active cases yields one row listing both case ids ascending" do
    first = make_case(patient: "pt_bnl_1")
    second = make_case(patient: "pt_bnl_1")
    make_case(patient: "pt_bnl_1", lifecycle_status: "intake")

    result = rows
    assert_equal 1, result.size
    assert_equal [ first.id, second.id ].sort, result.first.case_ids
    assert result.first.case_ids.all?(Integer)
  end

  test "an empty selection returns an empty frozen Array" do
    make_case(patient: "pt_bnl_1", status: "closed")

    result = rows
    assert_equal [], result
    assert_predicate result, :frozen?
  end

  # -- Last touchpoint ----------------------------------------------------------

  test "last_touchpoint_at is the latest completed_at across the person's matching cases" do
    first = make_case(patient: "pt_bnl_1")
    second = make_case(patient: "pt_bnl_1")
    make_task(first, completed_at: T1)
    make_task(second, completed_at: T3)
    make_task(first, completed_at: T2)

    row = rows.first
    assert_equal T3, row.last_touchpoint_at
    assert_equal T3.iso8601, row.last_touchpoint
  end

  test "pending, in_progress, cancelled and on_hold tasks are not touchpoints" do
    kase = make_case(patient: "pt_bnl_1")
    %w[pending in_progress cancelled on_hold].each do |status|
      task = make_task(kase, status: status)
      task.update_column(:completed_at, T3)
    end

    row = rows.first
    assert_nil row.last_touchpoint_at
    assert_equal NONE_RECORDED, row.last_touchpoint
  end

  test "a non-completed task with completed_at set does not outrank a real touchpoint" do
    kase = make_case(patient: "pt_bnl_1")
    make_task(kase, completed_at: T1)
    make_task(kase, status: "cancelled").update_column(:completed_at, T3)

    assert_equal T1, rows.first.last_touchpoint_at
  end

  test "a completed task with nil completed_at is not a touchpoint" do
    kase = make_case(patient: "pt_bnl_1")
    task = make_task(kase, completed_at: T1)
    task.update_column(:completed_at, nil)

    row = rows.first
    assert_nil row.last_touchpoint_at
    assert_equal NONE_RECORDED, row.last_touchpoint
  end

  test "a task on a non-matching case of the same person does not count" do
    matching = make_case(patient: "pt_bnl_1")
    closed = make_case(patient: "pt_bnl_1", status: "closed")
    other_stage = make_case(patient: "pt_bnl_1", lifecycle_status: "intake")
    make_task(matching, completed_at: T1)
    make_task(closed, completed_at: T3)
    make_task(other_stage, completed_at: T2)

    row = rows.first
    assert_equal [ matching.id ], row.case_ids
    assert_equal T1, row.last_touchpoint_at
  end

  test "no touchpoint gives nil and 'none recorded', never the case's created_at" do
    kase = make_case(patient: "pt_bnl_1")
    kase.update_column(:created_at, T1)

    row = rows.first
    assert_nil row.last_touchpoint_at
    assert_equal NONE_RECORDED, row.last_touchpoint
    refute_includes row.last_touchpoint, T1.iso8601
    refute_includes row.last_touchpoint, "2026"
  end

  test "last_touchpoint keeps fractional seconds and names the same instant as last_touchpoint_at" do
    fractional = Time.utc(2026, 3, 1, 12, 0, Rational(123_456, 1_000_000))
    kase = make_case(patient: "pt_bnl_frac")
    make_task(kase, completed_at: fractional)

    row = rows.first
    assert_equal fractional, row.last_touchpoint_at
    assert_equal "2026-03-01T12:00:00.123456Z", row.last_touchpoint
    assert_equal row.last_touchpoint_at, Time.iso8601(row.last_touchpoint)
  end

  test "a whole-second touchpoint renders without fractional seconds padding" do
    kase = make_case(patient: "pt_bnl_whole")
    make_task(kase, completed_at: T1)

    row = rows.first
    assert_equal T1.iso8601, row.last_touchpoint
    assert_equal "2026-03-01T12:00:00Z", row.last_touchpoint
  end

  # -- Tenant isolation ---------------------------------------------------------

  test "tenant is required: nil, empty and blank raise MissingTenantContextError" do
    [ nil, "", "  " ].each do |bad|
      assert_raises(Corvid::MissingTenantContextError) do
        Corvid::ByNameListService.new(tenant: bad, lifecycle_status: LIFECYCLE).rows
      end
    end
  end

  test "a nil tenant is never filled from the ambient tenant" do
    make_case(patient: "pt_bnl_1")

    with_tenant(TENANT) do
      assert_raises(Corvid::MissingTenantContextError) do
        Corvid::ByNameListService.new(tenant: nil, lifecycle_status: LIFECYCLE).rows
      end
    end
  end

  test "results never include another tenant's cases, even with the same patient_identifier" do
    mine = make_case(patient: "pt_bnl_1")
    theirs = make_case(patient: "pt_bnl_1", tenant: OTHER_TENANT)
    make_case(patient: "pt_bnl_9", tenant: OTHER_TENANT)
    make_task(theirs, completed_at: T3)

    result = rows
    assert_equal %w[pt_bnl_1], result.map(&:patient_identifier)
    assert_equal [ mine.id ], result.first.case_ids
    assert_nil result.first.last_touchpoint_at
    assert_equal NONE_RECORDED, result.first.last_touchpoint
  end

  test "a completed task of another tenant pointing at this tenant's case is not a touchpoint" do
    mine = make_case(patient: "pt_bnl_1")
    with_tenant(OTHER_TENANT) do
      foreign = Corvid::Task.new(
        taskable_type: "Corvid::Case",
        taskable_id: mine.id,
        tenant_identifier: OTHER_TENANT,
        description: "Synthetic foreign task",
        status: "completed",
        completed_at: T3
      )
      foreign.save!(validate: false)
    end
    assert_equal 1, Corvid::Task.unscoped.where(taskable_id: mine.id, tenant_identifier: OTHER_TENANT).count

    row = rows.first
    assert_nil row.last_touchpoint_at
    assert_equal NONE_RECORDED, row.last_touchpoint
  end

  test "works with no ambient tenant set and filters by the explicit tenant" do
    kase = make_case(patient: "pt_bnl_1")
    make_task(kase, completed_at: T2)
    make_case(patient: "pt_bnl_2", tenant: OTHER_TENANT)
    assert_nil Corvid::TenantContext.current_tenant_identifier

    result = rows
    assert_equal %w[pt_bnl_1], result.map(&:patient_identifier)
    assert_equal T2, result.first.last_touchpoint_at
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  test "a differing ambient tenant raises CrossTenantAccessError" do
    make_case(patient: "pt_bnl_1")

    with_tenant(OTHER_TENANT) do
      assert_raises(Corvid::CrossTenantAccessError) { rows }
    end
  end

  test "an ambient tenant equal to the explicit tenant works" do
    make_case(patient: "pt_bnl_1")

    with_tenant(TENANT) do
      assert_equal %w[pt_bnl_1], rows.map(&:patient_identifier)
    end
  end

  # -- Validation ---------------------------------------------------------------

  test "lifecycle_status outside Case::LIFECYCLE_STATUSES raises ArgumentError at construction" do
    [ "bogus", nil, "", :active_followup ].each do |bad|
      assert_raises(ArgumentError) do
        Corvid::ByNameListService.new(tenant: TENANT, lifecycle_status: bad)
      end
    end
  end

  test "every Case::LIFECYCLE_STATUSES value is accepted" do
    Corvid::Case::LIFECYCLE_STATUSES.each do |status|
      assert_nothing_raised do
        Corvid::ByNameListService.new(tenant: TENANT, lifecycle_status: status)
      end
    end
  end

  # -- Ordering -----------------------------------------------------------------

  test "no-touchpoint rows first, then ascending last_touchpoint_at, ties by patient_identifier" do
    late = make_case(patient: "pt_bnl_a")
    early = make_case(patient: "pt_bnl_b")
    tie_z = make_case(patient: "pt_bnl_z")
    tie_c = make_case(patient: "pt_bnl_c")
    make_case(patient: "pt_bnl_y")
    make_case(patient: "pt_bnl_x")
    make_task(late, completed_at: T3)
    make_task(early, completed_at: T1)
    make_task(tie_z, completed_at: T2)
    make_task(tie_c, completed_at: T2)

    assert_equal %w[pt_bnl_x pt_bnl_y pt_bnl_b pt_bnl_c pt_bnl_z pt_bnl_a],
                 rows.map(&:patient_identifier)
  end

  # -- Privacy of logs ----------------------------------------------------------

  test "Row#inspect and Row#to_s do not reveal the patient_identifier or touchpoint date" do
    kase = make_case(patient: "pt_bnl_secret_7")
    make_task(kase, completed_at: T1)

    row = rows.first
    [ row.inspect, row.to_s ].each do |text|
      refute_includes text, "pt_bnl_secret_7"
      refute_includes text, T1.iso8601
      refute_includes text, "2026-03-01"
    end
  end

  test "service #inspect does not reveal the tenant" do
    text = service.inspect
    refute_includes text, TENANT
  end

  # -- Amendment: non-String tenants are refused at construction ---------------

  test "an Array tenant is refused at construction and never returns rows" do
    make_case(patient: "pt_bnl_arr_a")
    make_case(patient: "pt_bnl_arr_b", tenant: OTHER_TENANT)
    assert_nil Corvid::TenantContext.current_tenant_identifier

    leaked = nil
    assert_raises(ArgumentError, Corvid::MissingTenantContextError) do
      leaked = Corvid::ByNameListService.new(tenant: [ TENANT, OTHER_TENANT ], lifecycle_status: LIFECYCLE).rows
    end
    assert_nil leaked
  end

  test "a Range tenant is refused at construction" do
    make_case(patient: "pt_bnl_rng")
    assert_nil Corvid::TenantContext.current_tenant_identifier

    assert_raises(ArgumentError, Corvid::MissingTenantContextError) do
      Corvid::ByNameListService.new(tenant: "a".."z", lifecycle_status: LIFECYCLE)
    end
  end

  test "a Symbol tenant is refused at construction" do
    make_case(patient: "pt_bnl_sym")
    assert_nil Corvid::TenantContext.current_tenant_identifier

    assert_raises(ArgumentError, Corvid::MissingTenantContextError) do
      Corvid::ByNameListService.new(tenant: :tnt_bnl_a, lifecycle_status: LIFECYCLE)
    end
  end

  test "an ActiveRecord relation tenant is refused at construction" do
    make_case(patient: "pt_bnl_rel_a")
    make_case(patient: "pt_bnl_rel_b", tenant: OTHER_TENANT)
    assert_nil Corvid::TenantContext.current_tenant_identifier

    assert_raises(ArgumentError, Corvid::MissingTenantContextError) do
      Corvid::ByNameListService.new(
        tenant: Corvid::Case.unscoped.select(:tenant_identifier),
        lifecycle_status: LIFECYCLE
      )
    end
  end

  # -- Amendment: caller's strings are not aliased ------------------------------

  test "mutating the caller's tenant string after construction does not change the tenant read" do
    make_case(patient: "pt_bnl_mut_a")
    make_case(patient: "pt_bnl_mut_b", tenant: OTHER_TENANT)

    t = +"tnt_bnl_a"
    s = Corvid::ByNameListService.new(tenant: t, lifecycle_status: "active_followup")
    t.replace("tnt_bnl_b")

    result = nil
    assert_nothing_raised { result = s.rows }
    assert_equal %w[pt_bnl_mut_a], result.map(&:patient_identifier)
  end

  test "mutating the caller's lifecycle_status string after construction changes neither inspect nor rows" do
    make_case(patient: "pt_bnl_mut_l")

    l = +"active_followup"
    s = Corvid::ByNameListService.new(tenant: TENANT, lifecycle_status: l)
    l.replace("pt_bnl_leak")

    refute_includes s.inspect, "pt_bnl_leak"
    assert_equal %w[pt_bnl_mut_l], s.rows.map(&:patient_identifier)
  end

  # -- Amendment: privacy hardening ---------------------------------------------

  test "Row#inspect does not reveal the case ids" do
    kase = make_case(patient: "pt_bnl_cid")

    row = rows.first
    refute_match(/case_ids/, row.inspect)
    refute_match(/\b#{kase.id}\b/, row.inspect)
  end

  test "pretty-printing a Row or the service reveals no identifier, date or tenant" do
    require "pp"
    kase = make_case(patient: "pt_bnl_pp_secret")
    make_task(kase, completed_at: T1)

    svc = service
    row = svc.rows.first
    [ PP.pp(row, +""), PP.pp(svc, +"") ].each do |text|
      refute_includes text, "pt_bnl_pp_secret"
      refute_includes text, T1.iso8601
      refute_includes text, "2026-03-01"
      refute_includes text, TENANT
    end
  end
end
