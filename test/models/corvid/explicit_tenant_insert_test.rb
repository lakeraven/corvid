# frozen_string_literal: true

require "test_helper"
require_relative "../../support/prc_service_line_fixtures"

# corvid#963: bulk writes on the PRC referral service line table write each
# row's own tenant. They never take the tenant from the ambient context or
# from a relation's scope, refuse a row for a different tenant than the
# ambient one, and refuse upsert outright: an id conflict could overwrite
# another tenant's line, and the tenant check sees only the incoming rows.
# The same rules hold on the class and on every relation class (`.all`,
# `.unscoped`, `.where(...)`, an association, a disable_joins relation).
class Corvid::ExplicitTenantInsertTest < ActiveSupport::TestCase
  include PrcServiceLineFixtures

  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"
  LINE = Corvid::PrcReferralServiceLine

  def make_referral(tenant = TENANT) = make_service_line_referral(tenant)
  def line_row(referral, **overrides) = service_line_row(referral, **overrides)
  def line_snapshot = service_line_snapshot

  # A hostile row for TENANT that reuses another tenant's line id.
  def hostile_line_row(victim_id, attacker)
    line_row(attacker, id: victim_id, service_code: "SVC999",
                       service_from: Date.new(1900, 1, 1), service_through: Date.new(2199, 12, 31))
  end

  # The relation a has_many :through with disable_joins: true returns.
  def disable_joins(model)
    ActiveRecord::DisableJoinsAssociationRelation.create(model, :id, [])
  end

  # -- every relation class is guarded ------------------------------------------

  test "service lines use the explicit tenant insert" do
    assert_includes LINE.ancestors, Corvid::ExplicitTenantInsert
  end

  test "every ActiveRecord::Delegation.delegated_classes relation class includes RelationWriters" do
    classes = ActiveRecord::Delegation.delegated_classes
    assert_includes classes, ActiveRecord::DisableJoinsAssociationRelation

    unguarded = classes.reject do |klass|
      LINE.relation_delegate_class(klass) <= Corvid::ExplicitTenantInsert::RelationWriters
    end
    assert_empty unguarded,
      "#{LINE.name} relation classes without RelationWriters: #{unguarded.map(&:name).join(', ')}"
  end

  # -- upsert is refused on the class -------------------------------------------

  CLASS_UPSERTS = {
    upsert: ->(row) { LINE.upsert(row) },
    upsert_all: ->(row) { LINE.upsert_all([ row ]) }
  }.freeze

  CLASS_UPSERTS.each do |name, writer|
    test "#{name} on service lines is refused and writes nothing" do
      row = line_row(make_referral)
      assert_raises(ActiveRecord::ReadOnlyRecord) { writer.call(row) }
      with_tenant(TENANT) do
        assert_raises(ActiveRecord::ReadOnlyRecord) { writer.call(row) }
      end
      with_tenant(OTHER_TENANT) do
        assert_raises(ActiveRecord::ReadOnlyRecord) { writer.call(row.stringify_keys) }
      end
      assert_empty line_snapshot
    end

    test "#{name} on service lines cannot overwrite another tenant's line through an id conflict" do
      LINE.insert_all([ line_row(make_referral(OTHER_TENANT)) ])
      before = line_snapshot
      hostile = hostile_line_row(before.first.first, make_referral(TENANT))

      assert_raises(ActiveRecord::ReadOnlyRecord) { writer.call(hostile) }
      with_tenant(TENANT) do
        assert_raises(ActiveRecord::ReadOnlyRecord) { writer.call(hostile) }
      end
      assert_equal before, line_snapshot
    end
  end

  test "upsert and upsert_all are refused on service lines for a new row" do
    referral = make_referral
    assert_raises(ActiveRecord::ReadOnlyRecord) { LINE.upsert(line_row(referral)) }
    assert_raises(ActiveRecord::ReadOnlyRecord) do
      LINE.upsert_all([ line_row(referral, service_code: "SVC964") ])
    end
    assert_equal 0, LINE.unscoped.count
  end

  test "insert-only bulk writes stay available on service lines" do
    LINE.insert_all([ line_row(make_referral(TENANT)) ])
    assert_equal 1, line_snapshot.size
  end

  # -- upsert is refused on every relation ----------------------------------------

  RELATION_UPSERTS = {
    "all.upsert" => ->(row, _ref) { LINE.all.upsert(row) },
    "all.upsert_all" => ->(row, _ref) { LINE.all.upsert_all([ row ]) },
    "unscoped.upsert" => ->(row, _ref) { LINE.unscoped.upsert(row) },
    "unscoped.upsert_all" => ->(row, _ref) { LINE.unscoped.upsert_all([ row ]) },
    "where(tenant).upsert_all" => ->(row, _ref) { LINE.where(tenant_identifier: TENANT).upsert_all([ row ]) },
    "unscoped.where(tenant).upsert_all" =>
      ->(row, _ref) { LINE.unscoped.where(tenant_identifier: TENANT).upsert_all([ row ]) },
    "referral.service_lines.upsert_all" => ->(row, ref) { ref.service_lines.upsert_all([ row ]) }
  }.freeze

  AMBIENTS = { "no ambient tenant" => nil, "under with_tenant(TENANT)" => TENANT }.freeze

  # With no ambient tenant, `.all`, `.where` and an association evaluate
  # TenantScoped's default scope before any writer is reached, and that read
  # guard raises MissingTenantContextError: also a refusal, failing closed.
  # Under an ambient tenant, and on any unscoped relation, the writer itself
  # must refuse with ReadOnlyRecord.
  def assert_refused(error, ambient, label)
    allowed = [ ActiveRecord::ReadOnlyRecord ]
    allowed << Corvid::MissingTenantContextError if ambient.nil?
    assert allowed.any? { |klass| error.is_a?(klass) },
      "#{label} should be refused (#{allowed.join(' or ')}); got #{describe(error)}"
  end

  RELATION_UPSERTS.each do |writer_name, writer|
    AMBIENTS.each do |ambient_label, ambient|
      test "#{writer_name} with #{ambient_label} cannot overwrite another tenant's line" do
        LINE.insert_all([ line_row(make_referral(OTHER_TENANT)) ])
        before = line_snapshot
        attacker = make_referral(TENANT)
        hostile = hostile_line_row(before.first.first, attacker)

        error = if ambient
          with_tenant(ambient) { attempt { writer.call(hostile, attacker) } }
        else
          attempt { writer.call(hostile, attacker) }
        end

        assert_equal before, line_snapshot,
          "#{writer_name} (#{ambient_label}) changed another tenant's line; raised: #{describe(error)}"
        assert_refused error, ambient, "#{writer_name} (#{ambient_label})"
      end
    end
  end

  test "an association upsert raises ReadOnlyRecord under an ambient tenant" do
    referral = make_referral

    assert_raises(ActiveRecord::ReadOnlyRecord) do
      with_tenant(TENANT) { referral.service_lines.upsert(line_row(referral)) }
    end
  end

  { "upsert" => ->(rel, row) { rel.upsert(row) },
    "upsert_all" => ->(rel, row) { rel.upsert_all([ row ]) } }.each do |writer_name, writer|
    test "disable_joins relation #{writer_name} is refused and leaves another tenant's line unchanged" do
      LINE.insert_all([ line_row(make_referral(OTHER_TENANT)) ])
      before = line_snapshot
      hostile = hostile_line_row(before.first.first, make_referral(TENANT))

      error = attempt { writer.call(disable_joins(LINE), hostile) }

      assert_equal before, line_snapshot,
        "disable_joins #{writer_name} changed another tenant's line; raised: #{describe(error)}"
      assert_kind_of ActiveRecord::ReadOnlyRecord, error,
        "disable_joins #{writer_name} should raise ReadOnlyRecord; got #{describe(error)}"
    end
  end

  # -- inserts through a relation refuse a row for another tenant ------------------

  RELATION_INSERTS = {
    "all.insert" => ->(row) { LINE.all.insert(row) },
    "all.insert!" => ->(row) { LINE.all.insert!(row) },
    "all.insert_all" => ->(row) { LINE.all.insert_all([ row ]) },
    "all.insert_all!" => ->(row) { LINE.all.insert_all!([ row ]) },
    "disable_joins insert_all" =>
      ->(row) { ActiveRecord::DisableJoinsAssociationRelation.create(LINE, :id, []).insert_all([ row ]) }
  }.freeze

  RELATION_INSERTS.each do |writer_name, writer|
    test "#{writer_name} under with_tenant refuses a row for another tenant and writes nothing" do
      row = line_row(make_referral(OTHER_TENANT))

      error = with_tenant(TENANT) { attempt { writer.call(row) } }

      assert_empty line_snapshot,
        "#{writer_name} wrote a row while the ambient tenant was #{TENANT}; raised: #{describe(error)}"
      assert_kind_of Corvid::CrossTenantAccessError, error,
        "#{writer_name} should raise CrossTenantAccessError; got #{describe(error)}"
    end
  end

  test "all.insert_all under with_tenant writes a row for the ambient tenant with its own tenant" do
    referral = make_referral(TENANT)
    with_tenant(TENANT) { LINE.all.insert_all([ line_row(referral) ]) }

    rows = line_snapshot
    assert_equal 1, rows.size
    assert_equal TENANT, rows.first[1]
    assert_equal referral.id, rows.first[2]
  end

  # -- a relation's scope is never merged into the rows -----------------------------

  test "an association insert_all writes the row's own referral, not the association's" do
    owner = make_referral
    other = make_referral

    with_tenant(TENANT) { owner.service_lines.insert_all([ line_row(other) ]) }

    assert_equal [ other.id ], LINE.unscoped.pluck(:prc_referral_id)
  end

  test "a where(tenant) relation does not fill in a missing tenant" do
    row = line_row(make_referral).except(:tenant_identifier)

    assert_raises(ActiveRecord::NotNullViolation) do
      ActiveRecord::Base.transaction(requires_new: true) do
        LINE.unscoped.where(tenant_identifier: TENANT).insert_all([ row ])
      end
    end
    assert_equal 0, LINE.unscoped.count
  end

  test "where(tenant) disable_joins relation writes another tenant's row with its own tenant" do
    other = make_referral(OTHER_TENANT)

    error = attempt { disable_joins(LINE).where(tenant_identifier: TENANT).insert_all([ line_row(other) ]) }

    rows = line_snapshot
    assert_nil error, "insert_all raised #{describe(error)}"
    assert_equal 1, rows.size
    assert_equal OTHER_TENANT, rows.first[1], "the row's tenant was rewritten from the relation's where"
    assert_equal other.id, rows.first[2]
  end

  test "where(tenant) disable_joins relation never fills in a missing tenant" do
    row = line_row(make_referral(TENANT)).except(:tenant_identifier)

    error = attempt { disable_joins(LINE).where(tenant_identifier: TENANT).insert_all([ row ]) }

    assert_empty line_snapshot, "a row without a tenant was written; raised: #{describe(error)}"
    refute_nil error, "a row without a tenant should be refused"
  end
end
