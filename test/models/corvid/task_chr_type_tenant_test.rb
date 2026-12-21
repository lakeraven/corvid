# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# corvid#901 amendment 2: fail-closed gaps in Corvid::Task.of_task_type and
# Corvid::Task.record_chr_work!.
#
# of_task_type: the explicit tenant_identifier must be a non-blank String equal
# to the current tenant context. Any other value (another tenant, an Array, a
# Symbol, or no context at all) raises before any query is built, so a caller
# never reads "this tenant has none" (a false determined-no) or gets a
# cross-tenant IN (...).
#
# record_chr_work!: the task_type keyword is the only way to type the task; an
# attrs hash that also carries "task_type" raises and creates no row.
#
# All identifiers below are synthetic.
class Corvid::TaskChrTypeTenantTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT_A = "tnt_chr_tenant_a"
  TENANT_B = "tnt_chr_tenant_b"

  # -- of_task_type: tenant must be the context tenant ------------------------

  test "of_task_type rejects an Array tenant" do
    seed_visits
    with_tenant(TENANT_A) do
      error = assert_raises(ArgumentError) do
        Corvid::Task.of_task_type("home_visit", tenant_identifier: [ TENANT_A, TENANT_B ])
      end
      refute_kind_of Corvid::Task::InvalidTaskType, error
    end
  end

  test "of_task_type rejects an Array tenant even inside unscoped" do
    seed_visits
    with_tenant(TENANT_A) do
      error = assert_raises(ArgumentError) do
        Corvid::Task.unscoped do
          Corvid::Task.of_task_type("home_visit", tenant_identifier: [ TENANT_A, TENANT_B ]).to_a
        end
      end
      refute_kind_of Corvid::Task::InvalidTaskType, error
    end
  end

  test "of_task_type rejects a Symbol tenant" do
    seed_visits
    with_tenant(TENANT_A) do
      error = assert_raises(ArgumentError) do
        Corvid::Task.of_task_type("home_visit", tenant_identifier: TENANT_A.to_sym)
      end
      refute_kind_of Corvid::Task::InvalidTaskType, error
    end
  end

  test "of_task_type without any tenant context raises and returns no rows" do
    seed_visits
    rows = nil
    assert_raises(StandardError) do
      rows = Corvid::Task.of_task_type("home_visit", tenant_identifier: TENANT_A).to_a
    end
    assert_nil rows
  end

  test "of_task_type inside unscoped with the context tenant returns only that tenant's rows" do
    a_visit, = seed_visits
    with_tenant(TENANT_A) do
      result = Corvid::Task.unscoped do
        Corvid::Task.of_task_type("home_visit", tenant_identifier: TENANT_A).to_a
      end
      assert_equal [ a_visit.id ], result.map(&:id)
      assert(result.all? { |t| t.tenant_identifier == TENANT_A })
    end
  end

  # -- record_chr_work!: no task_type override through attrs ------------------

  [ nil, "social_call", "transport" ].each do |value|
    test "record_chr_work! with attrs \"task_type\" => #{value.inspect} raises and creates no row" do
      with_tenant(TENANT_A) do
        kase = create_case
        before = Corvid::Task.unscoped.count
        error = assert_raises(ArgumentError) do
          Corvid::Task.record_chr_work!(
            taskable: kase,
            task_type: "home_visit",
            description: "Override attempt",
            **{ "task_type" => value }
          )
        end
        refute_kind_of Corvid::Task::InvalidTaskType, error
        assert_equal before, Corvid::Task.unscoped.count
      end
    end
  end

  private

  # One home_visit in each tenant plus a non-matching row in A.
  def seed_visits
    a_visit = with_tenant(TENANT_A) do
      kase = create_case
      Corvid::Task.create!(taskable: kase, description: "Transport A", task_type: "transport")
      Corvid::Task.create!(taskable: kase, description: "Visit A", task_type: "home_visit")
    end
    b_visit = with_tenant(TENANT_B) do
      Corvid::Task.create!(taskable: create_case, description: "Visit B", task_type: "home_visit")
    end
    [ a_visit, b_visit ]
  end

  def create_case(patient_identifier: "pt_chr_tenant_synthetic_1")
    create_case_record(patient_identifier: patient_identifier, lifecycle_status: "intake",
                       facility_identifier: "fac_chr_tenant_synthetic")
  end
end
