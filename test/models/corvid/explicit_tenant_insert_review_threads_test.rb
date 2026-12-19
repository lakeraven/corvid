# frozen_string_literal: true

require "test_helper"

# corvid#963, review threads on PR #1111: ExplicitTenantInsert overrides the
# class-level writers only. The same writers reached through an
# ActiveRecord::Relation (`.all`, `.unscoped`, `.where(...)`, an association)
# must be held to the same rules: upsert and upsert_all are refused with
# ActiveRecord::ReadOnlyRecord and never overwrite another tenant's row, and
# insert forms refuse a row for a tenant other than the ambient one.
class Corvid::ExplicitTenantInsertReviewThreadsTest < ActiveSupport::TestCase
  TENANT = "tnt_963"
  OTHER_TENANT = "tnt_963_other"
  FACILITY = "fac_963"
  FROM = Date.new(2026, 7, 1)
  THROUGH = Date.new(2026, 7, 31)
  LINE = Corvid::PrcReferralServiceLine
  AUDIT = Corvid::CoverageConfirmation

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

  # Runs the writer in a savepoint so a database error cannot poison the
  # test transaction, and returns the exception raised (or nil).
  def attempt
    ActiveRecord::Base.transaction(requires_new: true) { yield }
    nil
  rescue StandardError => e
    e
  end

  def describe(error)
    error.nil? ? "nothing was raised" : "#{error.class}: #{error.message.lines.first&.strip}"
  end

  # -- 1. upsert / upsert_all through a relation ---------------------------------

  # Each writer gets (model, hostile row, attacker referral or nil).
  LINE_UPSERTS = {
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

  LINE_UPSERTS.each do |writer_name, writer|
    AMBIENTS.each do |ambient_label, ambient|
      test "service lines: #{writer_name} with #{ambient_label} cannot overwrite another tenant's line" do
        LINE.insert_all([ line_row(make_referral(OTHER_TENANT)) ])
        before = line_snapshot
        victim_id = before.first.first
        attacker = make_referral(TENANT)
        hostile = line_row(attacker, id: victim_id, service_code: "SVC999",
                                     service_from: Date.new(1900, 1, 1), service_through: Date.new(2199, 12, 31))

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

  AUDIT_UPSERTS = {
    "all.upsert" => ->(row) { AUDIT.all.upsert(row) },
    "all.upsert_all" => ->(row) { AUDIT.all.upsert_all([ row ]) },
    "unscoped.upsert" => ->(row) { AUDIT.unscoped.upsert(row) },
    "unscoped.upsert_all" => ->(row) { AUDIT.unscoped.upsert_all([ row ]) },
    "where(tenant).upsert_all" => ->(row) { AUDIT.where(tenant_identifier: TENANT).upsert_all([ row ]) },
    "unscoped.where(tenant).upsert_all" =>
      ->(row) { AUDIT.unscoped.where(tenant_identifier: TENANT).upsert_all([ row ]) }
  }.freeze

  AUDIT_UPSERTS.each do |writer_name, writer|
    AMBIENTS.each do |ambient_label, ambient|
      test "coverage confirmations: #{writer_name} with #{ambient_label} cannot overwrite another tenant's audit row" do
        AUDIT.insert_all([ audit_row(OTHER_TENANT) ])
        before = audit_snapshot
        victim_id = before.first.first
        hostile = audit_row(TENANT, id: victim_id, answer: "covered", reason: "authorized")

        error = if ambient
          with_tenant(ambient) { attempt { writer.call(hostile) } }
        else
          attempt { writer.call(hostile) }
        end

        assert_equal before, audit_snapshot,
          "#{writer_name} (#{ambient_label}) changed another tenant's append-only audit row; raised: #{describe(error)}"
        assert_refused error, ambient, "#{writer_name} (#{ambient_label})"
      end
    end
  end

  # -- 2. insert forms through `.all` with a row for another tenant --------------

  LINE_INSERTS = {
    "all.insert" => ->(row) { LINE.all.insert(row) },
    "all.insert!" => ->(row) { LINE.all.insert!(row) },
    "all.insert_all" => ->(row) { LINE.all.insert_all([ row ]) },
    "all.insert_all!" => ->(row) { LINE.all.insert_all!([ row ]) }
  }.freeze

  LINE_INSERTS.each do |writer_name, writer|
    test "service lines: #{writer_name} under with_tenant refuses a row for another tenant and writes nothing" do
      other = make_referral(OTHER_TENANT)
      row = line_row(other)

      error = with_tenant(TENANT) { attempt { writer.call(row) } }

      assert_empty line_snapshot,
        "#{writer_name} wrote a row while the ambient tenant was #{TENANT}; raised: #{describe(error)}"
      assert_kind_of Corvid::CrossTenantAccessError, error,
        "#{writer_name} should raise CrossTenantAccessError; got #{describe(error)}"
    end
  end

  AUDIT_INSERTS = {
    "all.insert" => ->(row) { AUDIT.all.insert(row) },
    "all.insert!" => ->(row) { AUDIT.all.insert!(row) },
    "all.insert_all" => ->(row) { AUDIT.all.insert_all([ row ]) },
    "all.insert_all!" => ->(row) { AUDIT.all.insert_all!([ row ]) }
  }.freeze

  AUDIT_INSERTS.each do |writer_name, writer|
    test "coverage confirmations: #{writer_name} under with_tenant refuses a row for another tenant and writes nothing" do
      error = with_tenant(TENANT) { attempt { writer.call(audit_row(OTHER_TENANT)) } }

      assert_empty audit_snapshot,
        "#{writer_name} wrote a row while the ambient tenant was #{TENANT}; raised: #{describe(error)}"
      assert_kind_of Corvid::CrossTenantAccessError, error,
        "#{writer_name} should raise CrossTenantAccessError; got #{describe(error)}"
    end
  end

  # -- guards ---------------------------------------------------------------------

  test "service lines: all.insert_all under with_tenant writes a row for the ambient tenant with its own tenant" do
    referral = make_referral(TENANT)
    with_tenant(TENANT) { LINE.all.insert_all([ line_row(referral) ]) }

    rows = line_snapshot
    assert_equal 1, rows.size
    assert_equal TENANT, rows.first[1]
    assert_equal referral.id, rows.first[2]
  end

  test "coverage confirmations: all.insert_all under with_tenant writes a row for the ambient tenant with its own tenant" do
    with_tenant(TENANT) { AUDIT.all.insert_all([ audit_row(TENANT) ]) }

    rows = audit_snapshot
    assert_equal 1, rows.size
    assert_equal TENANT, rows.first[1]
  end
end
