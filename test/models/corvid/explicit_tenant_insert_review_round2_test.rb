# frozen_string_literal: true

require "test_helper"

# corvid#963, review round 2 on PR #1111: ExplicitTenantInsert guards three
# per-model relation classes, but ActiveRecord::Delegation.delegated_classes
# has four. The fourth, ActiveRecord::DisableJoinsAssociationRelation (what a
# has_many :through with disable_joins: true returns), reaches upsert,
# upsert_all and the insert forms unguarded: an upsert overwrites another
# tenant's row, an insert under an ambient tenant writes another tenant's
# row, and a relation carrying a tenant_identifier `where` merges it into
# the rows.
class Corvid::ExplicitTenantInsertReviewRound2Test < ActiveSupport::TestCase
  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"
  FACILITY = "fac_963"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)
  LINE = Corvid::PrcReferralServiceLine
  AUDIT = Corvid::CoverageConfirmation
  MODELS = [ LINE, AUDIT ].freeze

  # -- helpers ------------------------------------------------------------------

  def make_referral(tenant)
    Corvid::TenantContext.with_tenant(tenant) do
      kase = Corvid::Case.create!(patient_identifier: "pat_963_a", facility_identifier: FACILITY)
      Corvid::PrcReferral.create!(
        case: kase, referral_identifier: "ref_963_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY, status: "authorized", authorization_number: "AUTH-963-0001"
      )
    end
  end

  def line_row(referral, **overrides)
    now = Time.current
    {
      tenant_identifier: referral.tenant_identifier, facility_identifier: FACILITY,
      prc_referral_id: referral.id, service_code: "SVC963",
      service_from: FROM, service_through: THROUGH, created_at: now, updated_at: now
    }.merge(overrides)
  end

  def audit_row(tenant, **overrides)
    now = Time.current
    {
      tenant_identifier: tenant, facility_identifier: FACILITY,
      requested_by_identifier: "usr_963_clerk", requesting_organization_identifier: "org_963_facility",
      lookup_method: "authorization_number", service_code: "SVC963", service_date: FROM,
      answer: "could_not_determine", reason: "no_record", created_at: now, updated_at: now
    }.merge(overrides)
  end

  def line_snapshot
    LINE.unscoped.order(:id)
      .pluck(:id, :tenant_identifier, :prc_referral_id, :service_code, :service_from, :service_through)
  end

  def audit_snapshot
    AUDIT.unscoped.order(:id).pluck(:id, :tenant_identifier, :answer, :reason, :service_code, :service_date)
  end

  # The relation a has_many :through with disable_joins: true returns.
  def disable_joins(model)
    ActiveRecord::DisableJoinsAssociationRelation.create(model, :id, [])
  end

  def attempt
    ActiveRecord::Base.transaction(requires_new: true) { yield }
    nil
  rescue StandardError => e
    e
  end

  def describe(error)
    error.nil? ? "nothing was raised" : "#{error.class}: #{error.message.lines.first&.strip}"
  end

  # -- 1. every delegated relation class is guarded --------------------------------

  MODELS.each do |model|
    test "#{model.name}: every ActiveRecord::Delegation.delegated_classes relation class includes RelationWriters" do
      classes = ActiveRecord::Delegation.delegated_classes
      assert_includes classes, ActiveRecord::DisableJoinsAssociationRelation

      unguarded = classes.reject do |klass|
        model.relation_delegate_class(klass) <= Corvid::ExplicitTenantInsert::RelationWriters
      end
      assert_empty unguarded,
        "#{model.name} relation classes without RelationWriters: #{unguarded.map(&:name).join(', ')}"
    end
  end

  # -- 2. upsert / upsert_all through a disable_joins relation ---------------------

  { "upsert" => ->(rel, row) { rel.upsert(row) },
    "upsert_all" => ->(rel, row) { rel.upsert_all([ row ]) } }.each do |writer_name, writer|
    test "service lines: disable_joins relation #{writer_name} is refused and leaves another tenant's line unchanged" do
      LINE.insert_all([ line_row(make_referral(OTHER_TENANT)) ])
      before = line_snapshot
      attacker = make_referral(TENANT)
      hostile = line_row(attacker, id: before.first.first, service_code: "SVC999",
                                   service_from: Date.new(1900, 1, 1), service_through: Date.new(2199, 12, 31))

      error = attempt { writer.call(disable_joins(LINE), hostile) }

      assert_equal before, line_snapshot,
        "disable_joins #{writer_name} changed another tenant's line; raised: #{describe(error)}"
      assert_kind_of ActiveRecord::ReadOnlyRecord, error,
        "disable_joins #{writer_name} should raise ReadOnlyRecord; got #{describe(error)}"
    end

    test "coverage confirmations: disable_joins relation #{writer_name} is refused and leaves another tenant's audit row unchanged" do
      AUDIT.insert_all([ audit_row(OTHER_TENANT) ])
      before = audit_snapshot
      hostile = audit_row(TENANT, id: before.first.first, answer: "covered", reason: "authorized")

      error = attempt { writer.call(disable_joins(AUDIT), hostile) }

      assert_equal before, audit_snapshot,
        "disable_joins #{writer_name} changed another tenant's audit row; raised: #{describe(error)}"
      assert_kind_of ActiveRecord::ReadOnlyRecord, error,
        "disable_joins #{writer_name} should raise ReadOnlyRecord; got #{describe(error)}"
    end
  end

  # -- 3. insert_all of another tenant's row under an ambient tenant ---------------

  test "service lines: disable_joins relation insert_all under with_tenant refuses another tenant's row and writes nothing" do
    row = line_row(make_referral(OTHER_TENANT))

    error = with_tenant(TENANT) { attempt { disable_joins(LINE).insert_all([ row ]) } }

    assert_empty line_snapshot, "a row was written; raised: #{describe(error)}"
    assert_kind_of Corvid::CrossTenantAccessError, error,
      "should raise CrossTenantAccessError; got #{describe(error)}"
  end

  test "coverage confirmations: disable_joins relation insert_all under with_tenant refuses another tenant's row and writes nothing" do
    error = with_tenant(TENANT) { attempt { disable_joins(AUDIT).insert_all([ audit_row(OTHER_TENANT) ]) } }

    assert_empty audit_snapshot, "a row was written; raised: #{describe(error)}"
    assert_kind_of Corvid::CrossTenantAccessError, error,
      "should raise CrossTenantAccessError; got #{describe(error)}"
  end

  # -- 4. a tenant `where` on the relation is never merged into the rows ------------

  test "service lines: where(tenant) disable_joins relation writes another tenant's row with its own tenant" do
    other = make_referral(OTHER_TENANT)

    error = attempt { disable_joins(LINE).where(tenant_identifier: TENANT).insert_all([ line_row(other) ]) }

    rows = line_snapshot
    assert_nil error, "insert_all raised #{describe(error)}"
    assert_equal 1, rows.size
    assert_equal OTHER_TENANT, rows.first[1], "the row's tenant was rewritten from the relation's where"
    assert_equal other.id, rows.first[2]
  end

  test "coverage confirmations: where(tenant) disable_joins relation writes another tenant's row with its own tenant" do
    error = attempt { disable_joins(AUDIT).where(tenant_identifier: TENANT).insert_all([ audit_row(OTHER_TENANT) ]) }

    rows = audit_snapshot
    assert_nil error, "insert_all raised #{describe(error)}"
    assert_equal 1, rows.size
    assert_equal OTHER_TENANT, rows.first[1], "the row's tenant was rewritten from the relation's where"
  end

  test "service lines: where(tenant) disable_joins relation never fills in a missing tenant" do
    row = line_row(make_referral(TENANT)).except(:tenant_identifier)

    error = attempt { disable_joins(LINE).where(tenant_identifier: TENANT).insert_all([ row ]) }

    assert_empty line_snapshot, "a row without a tenant was written; raised: #{describe(error)}"
    refute_nil error, "a row without a tenant should be refused"
  end

  test "coverage confirmations: where(tenant) disable_joins relation never fills in a missing tenant" do
    row = audit_row(TENANT).except(:tenant_identifier)

    error = attempt { disable_joins(AUDIT).where(tenant_identifier: TENANT).insert_all([ row ]) }

    assert_empty audit_snapshot, "a row without a tenant was written; raised: #{describe(error)}"
    refute_nil error, "a row without a tenant should be refused"
  end
end
